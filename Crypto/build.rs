// Only here so that Cargo uses the build dependency, which sets a feature of OpenSSL.
fn main() {
    println!("cargo::rerun-if-changed=build.rs");
}
