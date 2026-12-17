fn main() {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    uniffi::uniffi_bindgen_main();
}
