//! 将 Sekai 局部合成 kernel 与共享原语源码绑定到内容身份，修改算法自动使旧缓存失效。
use sha2::{Digest, Sha256};

fn main() {
    let mut hash = Sha256::new();
    for file in [
        "build.rs",
        "src/lib.rs",
        "src/synth.rs",
        "../voxim_worldgen/src/noise.rs",
        "../voxim_worldgen/src/skin.rs",
        "../voxim_worldgen/src/tree_shapes.rs",
    ] {
        println!("cargo:rerun-if-changed={file}");
        let source = std::fs::read_to_string(file).unwrap().replace("\r\n", "\n");
        hash.update(file.as_bytes());
        hash.update([0]);
        hash.update(source.as_bytes());
    }
    println!(
        "cargo:rustc-env=VOXIM_SEKAI_KERNEL_IDENTITY=sekai_synth_v1@1+sha256:{:x}",
        hash.finalize()
    );
}
