//! 大规模浮空岛（Galaxia 5 km 级）专用世界生成内核与 DirtyCpu NIF。
//! 复用 `voxim_worldgen` 的表皮递归归约与噪声原语，但不修改 `voxim_worldgen` 任何字节。

#[allow(dead_code)]
#[path = "../../voxim_worldgen/src/noise.rs"]
mod noise;

#[allow(dead_code)]
#[path = "../../voxim_worldgen/src/skin.rs"]
mod skin;

mod island;

use rustler::{Binary, Env, Error, NifResult, OwnedBinary, Term};
pub use island::{
    classify_region, column_bounds, generate_body, mixed_rows, uniform_body, Config,
};

mod atoms {
    rustler::atoms! {
        mixed,
        uniform,
    }
}

fn decode_config(config: Term) -> NifResult<Config> {
    let tuple = rustler::types::tuple::get_tuple(config)?;
    let [seed, radius_m, citadel_radius_m, surface_y, max_depth_m, top_amplitude, bottom_roughness, soil_depth] =
        tuple.as_slice()
    else {
        return Err(Error::BadArg);
    };
    let parsed = Config {
        seed: seed.decode()?,
        radius_m: radius_m.decode()?,
        citadel_radius_m: citadel_radius_m.decode()?,
        surface_y: surface_y.decode()?,
        max_depth_m: max_depth_m.decode()?,
        top_amplitude: top_amplitude.decode()?,
        bottom_roughness: bottom_roughness.decode()?,
        soil_depth: soil_depth.decode()?,
    };
    if parsed.radius_m <= 0
        || parsed.citadel_radius_m < 0
        || parsed.max_depth_m <= 4
        || parsed.soil_depth < 0
        || parsed.top_amplitude < 0.0
        || parsed.bottom_roughness < 0.0
    {
        return Err(Error::BadArg);
    }
    Ok(parsed)
}

fn level_ok(level: i32) -> NifResult<()> {
    if (0..=5).contains(&level) {
        Ok(())
    } else {
        Err(Error::BadArg)
    }
}

fn binary<'a>(env: Env<'a>, bytes: Vec<u8>) -> NifResult<Binary<'a>> {
    let mut binary =
        OwnedBinary::new(bytes.len()).ok_or(Error::Term(Box::new("allocation_failed")))?;
    binary.as_mut_slice().copy_from_slice(&bytes);
    Ok(binary.release(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn generate_region<'a>(
    env: Env<'a>,
    level: i32,
    coord: (i32, i32, i32),
    config: Term<'a>,
) -> NifResult<Binary<'a>> {
    level_ok(level)?;
    let config = decode_config(config)?;
    binary(env, generate_body(level, [coord.0, coord.1, coord.2], &config))
}

#[rustler::nif(schedule = "DirtyCpu", name = "column_bounds")]
fn column_bounds_nif(level: i32, coord: (i32, i32), config: Term) -> NifResult<(i32, i32, i32, i32)> {
    level_ok(level)?;
    let config = decode_config(config)?;
    let [a, b, c, d] = column_bounds(level, [coord.0, coord.1], &config);
    Ok((a, b, c, d))
}

#[rustler::nif(name = "classify_region")]
fn classify_region_nif<'a>(
    env: Env<'a>,
    level: i32,
    ry: i32,
    bounds: (i32, i32, i32, i32),
    config: Term<'a>,
) -> NifResult<Term<'a>> {
    use rustler::Encoder;
    level_ok(level)?;
    let config = decode_config(config)?;
    Ok(
        match classify_region(level, ry, [bounds.0, bounds.1, bounds.2, bounds.3], &config) {
            Some(material) => (atoms::uniform(), material).encode(env),
            None => atoms::mixed().encode(env),
        },
    )
}

#[rustler::nif(name = "mixed_rows")]
fn mixed_rows_nif(level: i32, bounds: (i32, i32, i32, i32), config: Term) -> NifResult<Vec<i32>> {
    level_ok(level)?;
    let config = decode_config(config)?;
    Ok(mixed_rows(level, [bounds.0, bounds.1, bounds.2, bounds.3], &config))
}

#[rustler::nif(name = "uniform_body")]
fn uniform_body_nif(env: Env, level: i32, material: u16) -> NifResult<Binary> {
    level_ok(level)?;
    binary(env, uniform_body(level, material))
}

#[rustler::nif]
fn kernel_identity() -> &'static str {
    env!("VOXIM_FLOATING_ISLAND_KERNEL_IDENTITY")
}

rustler::init!("Elixir.VoxelRegion.FloatingIslandNative");
