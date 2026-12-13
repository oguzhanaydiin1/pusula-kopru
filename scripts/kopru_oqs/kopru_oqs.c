/*
 * Pusula Köprü: liboqs işlemlerini büyük yığınlı (stack) bir iş parçacığında çalıştırır.
 *
 * Classic McEliece'in taşınabilir (clean) uygulaması 1 MB'tan fazla yığın kullanır. Windows'ta ve
 * Android'de Dart'ın iş parçacıklarının yığını bundan küçüktür; doğrudan çağrılırsa uygulama çöker.
 * Bu küçük kütüphane, verilen liboqs fonksiyonunu 32 MB yığınlı yeni bir iş parçacığında çağırır ve
 * bitmesini bekler. liboqs'a bağlı değildir: fonksiyon adresini Dart verir (pq.dart).
 */
#include <stdint.h>
#include <stddef.h>

#if defined(_WIN32)
#include <windows.h>
#define KOPRU_API __declspec(dllexport)
#else
#include <pthread.h>
#define KOPRU_API __attribute__((visibility("default")))
#endif

#define KOPRU_STACK (32u * 1024u * 1024u)

typedef int32_t (*fn3_t)(void *, void *, void *);
typedef int32_t (*fn4_t)(void *, void *, void *, void *);

typedef struct {
  void *fn;
  int n;
  void *a[4];
  int32_t ret;
} job_t;

static void run_job(job_t *j) {
  if (j->n == 3) {
    j->ret = ((fn3_t)j->fn)(j->a[0], j->a[1], j->a[2]);
  } else {
    j->ret = ((fn4_t)j->fn)(j->a[0], j->a[1], j->a[2], j->a[3]);
  }
}

#if defined(_WIN32)
static DWORD WINAPI thread_main(LPVOID p) {
  run_job((job_t *)p);
  return 0;
}

static int32_t run(job_t *j) {
  HANDLE t = CreateThread(NULL, KOPRU_STACK, thread_main, j, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
  if (t == NULL) return -100;
  WaitForSingleObject(t, INFINITE);
  CloseHandle(t);
  return j->ret;
}
#else
static void *thread_main(void *p) {
  run_job((job_t *)p);
  return NULL;
}

static int32_t run(job_t *j) {
  pthread_attr_t attr;
  pthread_t t;
  if (pthread_attr_init(&attr) != 0) return -100;
  if (pthread_attr_setstacksize(&attr, KOPRU_STACK) != 0) {
    pthread_attr_destroy(&attr);
    return -101;
  }
  int rc = pthread_create(&t, &attr, thread_main, j);
  pthread_attr_destroy(&attr);
  if (rc != 0) return -102;
  pthread_join(t, NULL);
  return j->ret;
}
#endif

/* Sürüm: Dart doğru kütüphaneyi yüklediğini bununla denetler. */
KOPRU_API int32_t kopru_oqs_version(void) { return 1; }

/* int32_t fn(a0, a1, a2) — ör. OQS_KEM_keypair(kem, pk, sk) */
KOPRU_API int32_t kopru_oqs_run3(void *fn, void *a0, void *a1, void *a2) {
  job_t j = {fn, 3, {a0, a1, a2, NULL}, -1};
  return run(&j);
}

/* int32_t fn(a0, a1, a2, a3) — ör. OQS_KEM_encaps(kem, ct, ss, pk), OQS_KEM_decaps(kem, ss, ct, sk) */
KOPRU_API int32_t kopru_oqs_run4(void *fn, void *a0, void *a1, void *a2, void *a3) {
  job_t j = {fn, 4, {a0, a1, a2, a3}, -1};
  return run(&j);
}
