// SPDX-License-Identifier: MPL-2.0
// Standalone NDK smoke test. Link with AndroidArmCapabilities.c, --wrap=getauxval
// and the same FreeRDP/WinPR/OpenSSL archives as FloeRDPNative. No network I/O.
#include <asm/hwcap.h>
#include <freerdp/freerdp.h>
#include <openssl/ssl.h>
#include <jni.h>
#include <sys/auxv.h>

JNIEXPORT jint JNICALL Java_FloeRdpCheck_check(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    unsigned long caps = getauxval(AT_HWCAP);
    unsigned long caps2 = getauxval(AT_HWCAP2);
    if ((caps2 & HWCAP2_SVE2) && !(caps & HWCAP_SVE)) return 1;
    SSL_CTX *tls = SSL_CTX_new(TLS_client_method());
    if (!tls) return 2;
    SSL_CTX_free(tls);
    freerdp *client = freerdp_new();
    if (!client) return 3;
    BOOL initialized = freerdp_context_new(client);
    if (initialized) freerdp_context_free(client);
    freerdp_free(client);
    if (!initialized) return 4;
    return 0;
}
