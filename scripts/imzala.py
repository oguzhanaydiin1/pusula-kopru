#!/usr/bin/env python3
"""Pusula Köprü sürümlerini üç ayrı imzayla imzalar (CI'daki "Yayınla" işi çalıştırır).

    Ed25519 (klasik) + ML-DSA-65 (NIST FIPS 204) + SLH-DSA-SHAKE-256s (NIST FIPS 205)

Çıktı: Pusula-Kopru-Imzalar.json
    {"govde": base64(gövde), "ed25519": ..., "mldsa65": ..., "slhdsa": ...}
    gövde = {"uygulama", "surum", "dosyalar": {ad: {"boyut", "sha512"}}}
İmzalanan ileti: b"pusula-kopru guncelleme v1\\n" + gövde

Gizli anahtarlar ortam değişkenlerinden (GitHub sırları) base64 olarak okunur:
    KOPRU_IMZA_ED25519, KOPRU_IMZA_MLDSA65, KOPRU_IMZA_SLHDSA
Uygulama (lib/update_keys.dart) üçünü de doğrulamadan güncellemeyi kurmaz.

Kullanım: imzala.py <liboqs.so> <sürüm> <çıktı.json> <dosya>...
          imzala.py --dogrula <liboqs.so> <imzalar.json> <dosya>...   (açık anahtarlarla kontrol)
"""
import base64
import ctypes
import hashlib
import json
import os
import re
import sys

PREFIX = b"pusula-kopru guncelleme v1\n"
ALGS = {"mldsa65": b"ML-DSA-65", "slhdsa": b"SLH_DSA_PURE_SHAKE_256S"}


class _Sig(ctypes.Structure):
    _fields_ = [
        ("method_name", ctypes.c_char_p),
        ("alg_version", ctypes.c_char_p),
        ("claimed_nist_level", ctypes.c_uint8),
        ("euf_cma", ctypes.c_bool),
        ("suf_cma", ctypes.c_bool),
        ("sig_with_ctx_support", ctypes.c_bool),
        ("length_public_key", ctypes.c_size_t),
        ("length_secret_key", ctypes.c_size_t),
        ("length_signature", ctypes.c_size_t),
    ]


def _oqs(path):
    lib = ctypes.CDLL(path)
    lib.OQS_init()
    lib.OQS_SIG_new.restype = ctypes.POINTER(_Sig)
    lib.OQS_SIG_sign.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t),
                                 ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p]
    lib.OQS_SIG_verify.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t,
                                   ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p]
    return lib


def _pq_sign(lib, alg, msg, sk):
    s = lib.OQS_SIG_new(alg)
    if not s:
        raise SystemExit(f"{alg.decode()} liboqs'ta yok")
    assert len(sk) == s.contents.length_secret_key, f"{alg.decode()} gizli anahtar boyu yanlış"
    out = (ctypes.c_uint8 * s.contents.length_signature)()
    n = ctypes.c_size_t(len(out))
    if lib.OQS_SIG_sign(s, out, ctypes.byref(n), msg, len(msg), sk) != 0:
        raise SystemExit(f"{alg.decode()} imzalanamadı")
    lib.OQS_SIG_free(s)
    return bytes(out[: n.value])


def _pq_verify(lib, alg, msg, sig, pk):
    s = lib.OQS_SIG_new(alg)
    ok = lib.OQS_SIG_verify(s, msg, len(msg), sig, len(sig), pk) == 0
    lib.OQS_SIG_free(s)
    return ok


def _files(paths):
    out = {}
    for p in paths:
        h = hashlib.sha512()
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        out[os.path.basename(p)] = {"boyut": os.path.getsize(p), "sha512": h.hexdigest()}
    return out


def _public_keys():
    """Uygulamaya gömülü açık anahtarlar (lib/update_keys.dart)."""
    here = os.path.dirname(os.path.abspath(__file__))
    src = open(os.path.join(here, "..", "lib", "update_keys.dart"), encoding="utf-8").read()
    keys = {}
    for name in ("ed25519", "mldsa65", "slhdsa"):
        m = re.search(rf"k{name.capitalize()}Pub\s*=\s*'([A-Za-z0-9+/=]+)'", src)
        if not m:
            raise SystemExit(f"{name} açık anahtarı update_keys.dart'ta bulunamadı")
        keys[name] = base64.b64decode(m.group(1))
    return keys


def sign(lib_path, version, out_path, paths):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

    lib = _oqs(lib_path)
    body = json.dumps(
        {"uygulama": "pusula-kopru", "surum": version, "dosyalar": _files(paths)},
        ensure_ascii=False, sort_keys=True, separators=(",", ":"),
    ).encode("utf-8")
    msg = PREFIX + body
    env = {k: os.environ.get(f"KOPRU_IMZA_{k.upper()}", "").strip() for k in ("ed25519", "mldsa65", "slhdsa")}
    missing = [k for k, v in env.items() if not v]
    if missing:
        raise SystemExit("İmza anahtarı eksik: " + ", ".join(f"KOPRU_IMZA_{k.upper()}" for k in missing))
    ed = Ed25519PrivateKey.from_private_bytes(base64.b64decode(env["ed25519"]))
    doc = {
        "govde": base64.b64encode(body).decode(),
        "ed25519": base64.b64encode(ed.sign(msg)).decode(),
        "mldsa65": base64.b64encode(_pq_sign(lib, ALGS["mldsa65"], msg, base64.b64decode(env["mldsa65"]))).decode(),
        "slhdsa": base64.b64encode(_pq_sign(lib, ALGS["slhdsa"], msg, base64.b64decode(env["slhdsa"]))).decode(),
    }
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=1)
    verify(lib_path, out_path, paths)


def verify(lib_path, manifest_path, paths):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

    lib = _oqs(lib_path)
    keys = _public_keys()
    doc = json.load(open(manifest_path, encoding="utf-8"))
    body = base64.b64decode(doc["govde"])
    msg = PREFIX + body
    Ed25519PublicKey.from_public_bytes(keys["ed25519"]).verify(base64.b64decode(doc["ed25519"]), msg)
    for name in ("mldsa65", "slhdsa"):
        if not _pq_verify(lib, ALGS[name], msg, base64.b64decode(doc[name]), keys[name]):
            raise SystemExit(f"{name} imzası doğrulanamadı")
    listed = json.loads(body)["dosyalar"]
    for name, info in _files(paths).items():
        if listed.get(name) != info:
            raise SystemExit(f"{name}: özet tutmuyor")
    print(f"Üç imza da geçerli · {json.loads(body)['surum']} · {len(listed)} dosya")


if __name__ == "__main__":
    a = sys.argv[1:]
    if a and a[0] == "--dogrula":
        verify(a[1], a[2], a[3:])
    elif len(a) >= 4:
        sign(a[0], a[1], a[2], a[3:])
    else:
        print(__doc__)
        sys.exit(2)
