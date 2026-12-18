//! Binds the Emacs module ABI from the vendored `emacs-module.h`, so building
//! needs no Emacs headers installed.

fn main() {
    println!("cargo:rerun-if-changed=emacs-module.h");
    let out = std::path::PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    bindgen::Builder::default()
        .header("emacs-module.h")
        .allowlist_type("emacs_.*")
        .default_enum_style(bindgen::EnumVariation::NewType { is_bitfield: false, is_global: false })
        .layout_tests(false)
        .generate()
        .expect("bindings for emacs-module.h")
        .write_to_file(out.join("emacs.rs"))
        .expect("write bindings");
    println!("cargo:rerun-if-changed=egfx_abi.h");
    bindgen::Builder::default()
        .header("egfx_abi.h")
        .allowlist_type("egfx_.*")
        .allowlist_var("EGFX_.*")
        .default_enum_style(bindgen::EnumVariation::Consts)
        .prepend_enum_name(false)
        .layout_tests(false)
        .generate()
        .expect("bindings for egfx_abi.h")
        .write_to_file(out.join("egfx.rs"))
        .expect("write egfx bindings");
}
