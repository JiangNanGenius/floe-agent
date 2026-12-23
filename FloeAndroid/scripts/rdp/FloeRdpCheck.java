// SPDX-License-Identifier: MPL-2.0
// app_process entry point for check_arm64_init.c. Loads the test JNI bridge.
public final class FloeRdpCheck {
    private static native int check();
    public static void main(String[] args) {
        System.load(args[0]);
        int result = check();
        if (result != 0) throw new IllegalStateException("RDP init failed at " + result);
        System.out.println("TLS and FreeRDP initialized");
    }
}
