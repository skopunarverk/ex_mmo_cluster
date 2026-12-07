//! 将浮空岛内核与共享表皮/噪声源码绑定到独立内容身份，绝不干扰主世界 `voxim_worldgen` 身份。
use sha2::{Digest, Sha256};

fn main() {
    let mut hash = Sha256::new();
    for file in [
        "build.rs",
        "src/lib.rs",
        "src/island.rs",
        "../voxim_worldgen/src/noise.rs",
        "../voxim_worldgen/src/skin.rs",
    ] {
        println!("cargo:rerun-if-changed={file}");
        let source = std::fs::read_to_string(file).unwrap().replace("\r\n", "\n");
        hash.update(file.as_bytes());
        hash.update([0]);
        hash.update(source.as_bytes());
    }
    println!(
        "cargo:rustc-env=VOXIM_FLOATING_ISLAND_KERNEL_IDENTITY=floating_island_v1@1+sha256:{:x}",
        hash.finalize()
    );
}
