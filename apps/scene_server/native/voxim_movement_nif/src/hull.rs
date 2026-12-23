//! 船体连续碰撞。直接借用已安装版本中共享的实心块几何。
use super::{ChunkCoord, Error, NifResult, ResourceArc, Triple, WorldResource};
use parry3d_f64::{
    math::{Pose, Vector},
    query::{ShapeCastOptions, cast_shapes},
    shape::{Ball, Cuboid, Shape},
};

fn vec((x, y, z): Triple) -> Vector {
    Vector::new(x, y, z)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sweep_hull(
    resource: ResourceArc<WorldResource>,
    spheres: Vec<(Triple, Triple, f64)>,
    solids: Vec<(Triple, Triple)>,
    size: f64,
) -> NifResult<Option<(f64, Triple)>> {
    let mut best = None;
    let mut options = ShapeCastOptions {
        max_time_of_impact: 1.0,
        stop_at_penetration: false,
        ..Default::default()
    };
    for (start, end, radius) in spheres {
        let a = vec(start);
        let b = vec(end);
        let delta = b - a;
        let ball = Ball::new(radius);
        let mut test = |origin: Vector, shape: &dyn Shape| -> NifResult<()> {
            let local = a - origin;
            if let Some(hit) = cast_shapes(
                &Pose::IDENTITY,
                Vector::ZERO,
                shape,
                &Pose::translation(local.x, local.y, local.z),
                delta,
                &ball,
                options,
            )
            .map_err(|_| Error::BadArg)?
            {
                let n = hit.normal1;
                if delta.dot(n) < 0.0 && hit.time_of_impact <= options.max_time_of_impact {
                    options.max_time_of_impact = hit.time_of_impact;
                    best = Some((hit.time_of_impact, (n.x, n.y, n.z)));
                }
            }
            Ok(())
        };
        let lo = ((a.min(b) - Vector::splat(radius)) / size).floor();
        let hi = ((a.max(b) + Vector::splat(radius)) / size).floor();
        for x in lo.x as i32..=hi.x as i32 {
            for y in lo.y as i32..=hi.y as i32 {
                for z in lo.z as i32..=hi.z as i32 {
                    if let Some(shape) = resource
                        .0
                        .compiled_chunk(ChunkCoord { x, y, z })
                        .and_then(|chunk| chunk.shape.as_ref())
                    {
                        test(
                            Vector::new(x as f64, y as f64, z as f64) * size,
                            shape.as_ref(),
                        )?;
                    }
                }
            }
        }
        for &(center, half) in &solids {
            test(vec(center), &Cuboid::new(vec(half)))?;
        }
    }
    Ok(best)
}
