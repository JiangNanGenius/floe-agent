// SPDX-License-Identifier: MPL-2.0
#if defined(__ANDROID__) && defined(__aarch64__)
#include <asm/hwcap.h>
#include <sys/auxv.h>

// Some Android kernels expose SVE2 without enabling the base SVE register
// state. OpenSSL's constructor would execute CNTB before JNI even loads.
// Normalize only that contradictory bit, locally in the linked Android image.
// This does not change libc, environment variables or any other shared object.
extern unsigned long __real_getauxval(unsigned long type);

__attribute__((visibility("hidden")))
unsigned long __wrap_getauxval(unsigned long type) {
    const unsigned long value = __real_getauxval(type);
    if (type == AT_HWCAP2 && (value & HWCAP2_SVE2) &&
        !(__real_getauxval(AT_HWCAP) & HWCAP_SVE)) {
        return value & ~(unsigned long)HWCAP2_SVE2;
    }
    return value;
}
#endif

#if defined(__ANDROID__)
#include <jni.h>

// WinPR is a private static dependency. Android loads floe_jni directly,
// so its VM must be forwarded to WinPR's otherwise hidden load hook.
__attribute__((visibility("default")))
jint floe_rdp_attach_vm(JavaVM *vm) {
    return JNI_OnLoad(vm, NULL);
}
#endif
