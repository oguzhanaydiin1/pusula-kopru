import 'package:flutter/foundation.dart';

// Uygulamaya derlenip gömülen yerel kütüphanelerin lisansları. Dart paketlerininkini Flutter
// kendisi ekler; liboqs yerel (C) olduğu için onu biz ekliyoruz. MIT lisansı, lisans metninin
// uygulamayla birlikte gösterilmesini şart koşar.

const _liboqsAlgs = '''Pusula Köprü, liboqs 0.16.0'dan yalnız şu yöntemleri kullanır:
- ML-KEM-1024 (mlkem-native): MIT, Apache-2.0 ya da ISC
- FrodoKEM-1344: MIT
- HQC-5: kamu malı (public domain)
- Classic McEliece 6688128 (PQClean): kamu malı (public domain)
- ML-DSA-65 (mldsa-native): MIT, Apache-2.0 ya da ISC
- SLH-DSA SHAKE-256s (slhdsa-c): MIT, ISC ya da Apache-2.0''';

const _liboqs = r'''The MIT license, the text of which is below, applies to liboqs in general.
liboqs includes some third party libraries or modules that are licensed
differently; the corresponding subfolder contains the license that applies in
that case.


Copyright (c) 2016-2024 The Open Quantum Safe project authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.''';

const _kopruOqs = '''kopru_oqs: Pusula Köprü'nün liboqs ile arasındaki küçük C katmanı.
Copyright (c) 2026 Oğuzhan Aydın / OA Labs.''';

void registerNativeLicenses() {
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(['liboqs (Open Quantum Safe)'], _liboqs);
    yield const LicenseEntryWithLineBreaks(['liboqs (Open Quantum Safe)'], _liboqsAlgs);
    yield const LicenseEntryWithLineBreaks(['kopru_oqs'], _kopruOqs);
  });
}
