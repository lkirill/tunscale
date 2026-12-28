fn main() {
    println!("cargo:rerun-if-changed=src/client_identity.c");
    cc::Build::new()
        .file("src/client_identity.c")
        .compile("client_identity");
    println!("cargo:rustc-link-lib=framework=Security");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
}
