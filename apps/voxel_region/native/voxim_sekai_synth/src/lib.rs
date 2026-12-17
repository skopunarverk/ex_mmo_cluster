//! Sekai 图集驱动的体素局部合成 DirtyCpu NIF；坐标始终是 canonical Y-up。
#[allow(dead_code)]
#[path = "../../voxim_worldgen/src/noise.rs"]
mod noise;
#[path = "../../voxim_worldgen/src/skin.rs"]
mod skin;
#[path = "../../voxim_worldgen/src/tree_shapes.rs"]
mod tree_shapes;
mod synth;

use rustler::{Binary, Env, Error, NifResult, OwnedBinary, Term};
pub use synth::{
    classify_region, column_bounds, generate_body, mixed_rows, uniform_body, AtlasTileRef,
    SynthConfig, TileWindow,
};

mod atoms {
    rustler::atoms! {
        mixed,
        uniform,
    }
}

fn decode_config(config: Term) -> NifResult<SynthConfig> {
    let tuple = rustler::types::tuple::get_tuple(config)?;
    let [seed, sea_level, soil_depth, cave_max_depth, micro_relief_m, tile_size_m, grid_step_m] =
        tuple.as_slice()
    else {
        return Err(Error::BadArg);
    };
    let cfg = SynthConfig {
        seed: seed.decode()?,
        sea_level: sea_level.decode()?,
        soil_depth: soil_depth.decode()?,
        cave_max_depth: cave_max_depth.decode()?,
        micro_relief_m: micro_relief_m.decode()?,
        tile_size_m: tile_size_m.decode()?,
        grid_step_m: grid_step_m.decode()?,
    };
    if cfg.tile_size_m <= 0
        || cfg.grid_step_m <= 0
        || cfg.tile_size_m % cfg.grid_step_m != 0
        || cfg.micro_relief_m < 0.0
        || !cfg.micro_relief_m.is_finite()
    {
        return Err(Error::BadArg);
    }
    Ok(cfg)
}

fn decode_tiles<'a>(
    tiles_term: Vec<((i32, i32), Binary<'a>)>,
    cfg: &SynthConfig,
) -> NifResult<Vec<AtlasTileRef<'a>>> {
    let expected_v1 = cfg.expected_tile_bytes();
    let expected_v2 = cfg.expected_tile_bytes_v2();
    let side = cfg.samples_per_side();
    let mut out = Vec::with_capacity(tiles_term.len());
    for ((tx, tz), bin) in tiles_term {
        let slice = bin.as_slice();
        let has_v2 = if slice.len() == expected_v2 {
            true
        } else if slice.len() == expected_v1 {
            false
        } else {
            return Err(Error::BadArg);
        };
        out.push(AtlasTileRef {
            tx,
            tz,
            data: slice,
            side,
            has_v2,
        });
    }
    Ok(out)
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
    tiles: Vec<((i32, i32), Binary<'a>)>,
) -> NifResult<Binary<'a>> {
    level_ok(level)?;
    let cfg = decode_config(config)?;
    let tile_refs = decode_tiles(tiles, &cfg)?;
    let window = TileWindow::new(tile_refs, cfg);
    binary(env, generate_body(level, [coord.0, coord.1, coord.2], &window))
}

#[rustler::nif(schedule = "DirtyCpu", name = "column_bounds")]
fn column_bounds_nif<'a>(
    level: i32,
    coord: (i32, i32),
    config: Term<'a>,
    tiles: Vec<((i32, i32), Binary<'a>)>,
) -> NifResult<(i32, i32, i32, i32)> {
    level_ok(level)?;
    let cfg = decode_config(config)?;
    let tile_refs = decode_tiles(tiles, &cfg)?;
    let window = TileWindow::new(tile_refs, cfg);
    let [a, b, c, d] = column_bounds(level, [coord.0, coord.1], &window);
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
    let cfg = decode_config(config)?;
    Ok(
        match classify_region(level, ry, [bounds.0, bounds.1, bounds.2, bounds.3], &cfg) {
            Some(material) => (atoms::uniform(), material).encode(env),
            None => atoms::mixed().encode(env),
        },
    )
}

#[rustler::nif(name = "mixed_rows")]
fn mixed_rows_nif(level: i32, bounds: (i32, i32, i32, i32), config: Term) -> NifResult<Vec<i32>> {
    level_ok(level)?;
    let cfg = decode_config(config)?;
    Ok(mixed_rows(level, [bounds.0, bounds.1, bounds.2, bounds.3], &cfg))
}

#[rustler::nif(name = "uniform_body")]
fn uniform_body_nif(env: Env, level: i32, material: u16) -> NifResult<Binary> {
    level_ok(level)?;
    binary(env, uniform_body(level, material))
}

#[rustler::nif]
fn kernel_identity() -> &'static str {
    env!("VOXIM_SEKAI_KERNEL_IDENTITY")
}

rustler::init!("Elixir.VoxelRegion.SekaiNative");
