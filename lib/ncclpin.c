#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <sched.h>
#include <dlfcn.h>
#include <errno.h>

/* libncclpin.so v3 - DGX Spark NCCL/EngineCore 线程绑核 shim
 * 依据: plan-cpu-cluster0-nccl-pin-2026-08-10.md (用户批准)
 * v3 变更: 补充 pt_nccl 与 pt_tcpstore 前缀 (PyTorch NCCL 实测线程名)
 *          + VLLM::EngineC 前缀 (comm 15 字符截断)
 * 布局: NCCL 前缀 / Proxy / pt_nccl / pt_tcpstore => CPU 0-4 (A725 隔离核)
 *       EngineCore / VLLM::EngineC => CPU 5-9 (X925 集群0)
 *       其他 => CPU 5-19
 */
static void pin_pthread(pthread_t th, const char *tag, int lo, int hi) {
    cpu_set_t set; CPU_ZERO(&set);
    for (int c = lo; c <= hi; c++) CPU_SET(c, &set);
    if (pthread_setaffinity_np(th, sizeof(set), &set) == 0) {
        fprintf(stderr, "[libncclpin] %s => CPU %d-%d\n", tag, lo, hi);
    } else {
        fprintf(stderr, "[libncclpin] %s pin fail(%s)\n", tag, strerror(errno));
    }
}

__attribute__((constructor))
static void ncclpin_ctor(void) {
    cpu_set_t set; CPU_ZERO(&set);
    for (int c = 5; c <= 9; c++) CPU_SET(c, &set);
    sched_setaffinity(0, sizeof(set), &set);
}

int pthread_setname_np(pthread_t thread, const char *name) {
    static int (*real)(pthread_t, const char *) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "pthread_setname_np");
    int rc = real(thread, name);
    if (rc == 0 && name) {
        if (strncmp(name, "NCCL", 4) == 0 || strstr(name, "Proxy") != NULL ||
            strncmp(name, "pt_nccl", 7) == 0 || strncmp(name, "pt_tcpstore", 11) == 0) {
            pin_pthread(thread, name, 0, 4);
        } else if (strncmp(name, "EngineCore", 10) == 0 || strncmp(name, "VLLM::EngineC", 13) == 0) {
            pin_pthread(thread, name, 5, 9);
        } else {
            pin_pthread(thread, name, 5, 19);
        }
    }
    return rc;
}

typedef struct { void *(*fn)(void *); void *arg; } wrap_t;
static void *thread_entry(void *p) {
    wrap_t *w = (wrap_t *)p;
    void *(*fn)(void *) = w->fn;
    void *arg = w->arg;
    free(w);
    pin_pthread(pthread_self(), "default", 5, 19);
    return fn(arg);
}
int pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                   void *(*start_routine)(void *), void *arg) {
    static int (*real)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "pthread_create");
    wrap_t *w = malloc(sizeof(wrap_t));
    if (!w) return real(thread, attr, start_routine, arg);
    w->fn = start_routine;
    w->arg = arg;
    return real(thread, attr, thread_entry, w);
}
