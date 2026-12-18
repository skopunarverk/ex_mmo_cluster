//! VXPD 精细叶的有界纯编译与 24 向旋转投影。局部码 0 为空气，非零码按正式材质升序。
use rustler::{Binary,Atom};
rustler::atoms!{invalid_definition,definition_bytes_limit,density_exceeded,fine_unsupported}
const BAD:&str="invalid_definition";
type BrickCounts = Vec<(u16, Vec<(u16, u16)>)>;
type Summary = (u8, Vec<u32>, Vec<u16>, [u32; 3], BrickCounts);

/// 已由所属目录核对正式材质身份，返回类别标志（0=Solid / 1=Decor）、按叶表排序的总体积、
/// 按 `def_mask` 置位序排列的代表材质、三档合面数及逐砖分材质精格计数（用于雕花半实砖精确整数守恒）。
#[rustler::nif(schedule = "DirtyCpu")]
fn compile_fine(
    raw: Binary,
    ids: Vec<u16>,
) -> Result<(u8, Vec<u32>, Vec<u16>, (u32, u32, u32), BrickCounts), Atom> {
    compile(raw.as_slice(), &ids)
        .map(|(flags, counts, reps, [a, b, c], bricks)| (flags, counts, reps, (a, b, c), bricks))
        .map_err(|e| match e {
            "definition_bytes_limit" => definition_bytes_limit(),
            "density_exceeded" => density_exceeded(),
            "fine_unsupported" => fine_unsupported(),
            _ => invalid_definition(),
        })
}

fn cross(a:[i32;3],b:[i32;3])->[i32;3]{
    [a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]]
}

/// 规范 24 向有符号置换矩阵，与 `MmoContracts.Voxel.Refined.rotation/1` 逐位一致。
pub(crate) fn rotation(orientation:u8)->[[i32;3];3]{
    const BASES:[[[i32;3];2];6]=[
        [[1,0,0],[0,1,0]], [[1,0,0],[0,-1,0]],
        [[0,-1,0],[1,0,0]], [[0,1,0],[-1,0,0]],
        [[1,0,0],[0,0,1]], [[1,0,0],[0,0,-1]],
    ];
    let [mut ax,ay]=BASES[(orientation/4) as usize];
    for _ in 0..(orientation%4){ax=cross(ax,ay);}
    let az=cross(ax,ay);
    [[ax[0],ay[0],az[0]],[ax[1],ay[1],az[1]],[ax[2],ay[2],az[2]]]
}

/// 预计算单次旋转的轴置换、符号与原点偏移（负轴减一），与 `Refined.footprint/3` 等价。
pub(crate) fn transform_params(anchor:[i64;3],orientation:u8)->[(usize,i64,i64);3]{
    let r=rotation(orientation);
    let mut out=[(0usize,1i64,0i64);3];
    for d in 0..3{
        let row=r[d];
        let axis=if row[0]!=0 {0} else if row[1]!=0 {1} else {2};
        let sign=i64::from(row[axis]);
        out[d]=(axis,sign,anchor[d]+sign.min(0));
    }
    out
}

#[inline]
pub(crate) fn transform_brick(p:[i64;3],params:&[(usize,i64,i64);3])->[i64;3]{
    [
        params[0].1*p[params[0].0]+params[0].2,
        params[1].1*p[params[1].0]+params[1].2,
        params[2].1*p[params[2].0]+params[2].2,
    ]
}

fn take<'a>(b:&mut &'a [u8],len:usize)->Result<&'a [u8],&'static str>{
    let (head,tail)=b.split_at_checked(len).ok_or(BAD)?;
    *b=tail;
    Ok(head)
}
fn decode_brick(src:&mut &[u8],k:usize)->Result<[u8;512],&'static str>{
    match take(src,1)?[0] {
        0 => {
            let m=take(src,1)?[0];
            if m==0 || usize::from(m)>k{return Err(BAD)}
            Ok([m;512])
        }
        1 => {
            let header=take(src,2)?;
            let n=header[0] as usize;
            let width=header[1] as usize;
            if n<2 || width!=match n {2=>1,3..=4=>2,5..=16=>4,_=>8} {return Err(BAD)}
            let pal=take(src,n)?;
            if pal[n-1] as usize>k || pal.windows(2).any(|v|v[0]>=v[1]) {return Err(BAD)}
            let codes=take(src,64*width)?;
            let mut used=[false;256];
            let mut cells=[0;512];
            for (i,cell) in cells.iter_mut().enumerate(){
                let offset=i*width;
                let code=(codes[offset/8] as usize>>(offset%8))&((1<<width)-1);
                *cell=*pal.get(code).ok_or(BAD)?;
                used[code]=true;
            }
            if used[..n].contains(&false) {return Err(BAD)}
            Ok(cells)
        }
        _=>Err(BAD),
    }
}
fn index(x:usize,y:usize,z:usize,n:usize)->usize{x+n*(y+n*z)}
// 按原始体积直接投票。叶索引按正式 ID 升序，等票取小者。
fn mode(values:impl Iterator<Item=u8>)->u8{
    let mut freq=[0u16;256];
    let mut best=0;
    for m in values.filter(|&v|v>0){
        let i=m as usize;
        freq[i]+=1;
        if freq[i]>freq[best] || (freq[i]==freq[best] && i<best){best=i}
    }
    best as u8
}

fn compile(raw:&[u8],ids:&[u16])->Result<Summary,&'static str>{
    if raw.len()>65536{return Err("definition_bytes_limit")}
    if raw.len()<74 || &raw[..6]!=b"VXB1\x40\x08" || raw[6]>1 || raw[7]!=0 || ids.is_empty() || ids.len()>255 ||
       ids[0]==0 || ids.windows(2).any(|v|v[0]>=v[1]) {return Err(BAD)}
    let flags=raw[6];
    let mut src=&raw[72..];
    let mut counts=vec![0u32;ids.len()];
    let mut reps=Vec::new();
    let mut brick_entries: BrickCounts = Vec::new();
    let mut full=vec![0u8;64*64*64];
    let mut half=vec![0u8;32*32*32];
    let mut coarse=[0u8;512];
    for (i,brick) in coarse.iter_mut().enumerate(){
        if raw[8+i/8]&(1<<(i%8))==0{continue}
        let cells=decode_brick(&mut src,ids.len())?;
        // Phase 3 放开 Solid 雕花半实砖（n_b ∈ 1..512），拒绝全空伪置位砖。
        *brick=mode(cells.iter().copied());
        if *brick==0{return Err(BAD)}
        reps.push(ids[usize::from(*brick)-1]);
        let (x,y,z)=(i%8,i/8%8,i/64);
        let mut brick_freq = vec![0u16; ids.len()];
        let mut brick_total: u16 = 0;
        for (j,&m) in cells.iter().enumerate(){
            if m!=0{
                let idx_m = usize::from(m)-1;
                counts[idx_m]+=1;
                brick_freq[idx_m]+=1;
                brick_total+=1;
                full[index(x*8+j%8,y*8+j/8%8,z*8+j/64,64)]=m;
            }
        }
        let per_mat: Vec<(u16, u16)> = brick_freq
            .iter()
            .enumerate()
            .filter_map(|(k, &c)| if c > 0 { Some((ids[k], c)) } else { None })
            .collect();
        brick_entries.push((brick_total, per_mat));
        for j in 0..64{
            let (a,b,c)=(j%4,j/4%4,j/16);
            let start=index(2*a,2*b,2*c,8);
            half[index(x*4+a,y*4+b,z*4+c,32)]=mode([0,1,8,9,64,65,72,73].into_iter().map(|d|cells[start+d]));
        }
    }
    if !src.is_empty() || counts.contains(&0){return Err(BAD)}
    if ids.len()>16{return Err("density_exceeded")}
    Ok((flags,counts,reps,[quads(&full,64,16000)?,quads(&half,32,8000)?,quads(&coarse,8,3072)?],brick_entries))
}

// 每个朝向按切平面先扩宽后扩高。只有一类不透明材质通道，AO 不进入合面键。
fn quads(cells:&[u8],n:usize,limit:u32)->Result<u32,&'static str>{
    let mut faces=vec![0;n*n];
    let mut count=0;
    for [axis,u,v] in [[1,n,n*n],[n,1,n*n],[n*n,1,n]] {
        for positive in [true,false]{
            for plane in 0..n{
                let border=if positive{plane==n-1}else{plane==0};
                for (i,f) in faces.iter_mut().enumerate(){
                    let p=axis*plane+u*(i%n)+v*(i/n);
                    *f=if border || cells[if positive{p+axis}else{p-axis}]==0 {cells[p]}else{0};
                }
                for i in 0..n*n{
                    let key=faces[i];
                    if key==0{continue}
                    count+=1;
                    if count>limit{return Err("density_exceeded")}
                    let mut width=1;
                    while i%n+width<n && faces[i+width]==key {width+=1}
                    for j in (i..n*n).step_by(n){
                        if faces[j..j+width].iter().any(|&m|m!=key){break}
                        faces[j..j+width].fill(0);
                    }
                }
            }
        }
    }
    Ok(count)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn one(brick: &[u8]) -> Vec<u8> {
        let mut raw = b"VXB1\x40\x08\x01\x00".to_vec();
        raw.extend([0;64]);
        raw[8]=1;
        raw.extend(brick);
        raw
    }

    #[test]
    fn fine_single_brick_and_final_merge_key(){
        let a=compile(&one(&[0,1]), &[11]).unwrap();
        assert_eq!(a, (1, vec![512], vec![11], [6,6,6], vec![(512, vec![(11, 512)])]));
        let mut b=one(&[1,2,1,1,2]);
        b.extend([0xf0;64]);
        let a=compile(&b,&[1,65]).unwrap();
        assert_eq!(a.0, 1);
        assert_eq!(a.2, [1]);
        // 两材质相邻只保留外表面，AO 不分裂平面。
        assert_eq!(a.3, [10,10,6]);
        assert_eq!(a.4, vec![(512, vec![(1, 256), (65, 256)])]);
    }

    #[test]
    fn fine_solid_accepts_carved_semi_bricks_and_emits_exact_brick_counts(){
        let mut full_solid = one(&[0,1]);
        full_solid[6] = 0; // flags = 0 (Solid)
        assert_eq!(
            compile(&full_solid, &[11]),
            Ok((0, vec![512], vec![11], [6,6,6], vec![(512, vec![(11, 512)])]))
        );

        // Phase 3 Solid 雕花半实砖（256 非空精格）必须接纳并返回精确分砖精格数
        let mut semi_solid = one(&[1,2,1,0,1]);
        semi_solid[6] = 0;
        semi_solid.extend([0xf0;64]);
        let res = compile(&semi_solid, &[11]).unwrap();
        assert_eq!(res.0, 0);
        assert_eq!(res.1, vec![256]);
        assert_eq!(res.2, vec![11]);
        assert_eq!(res.4, vec![(256, vec![(11, 256)])]);

        // 未知标志位拒绝 invalid_definition
        let mut bad_flag = one(&[0,1]);
        bad_flag[6] = 2;
        assert_eq!(compile(&bad_flag, &[11]), Err("invalid_definition"));
    }

    #[test]
    fn fine_transform_brick_handles_negative_axis_lower_bound(){
        // o=0: +X,+Y,+Z -> anchor + p
        let p0 = transform_params([8, 0, 0], 0);
        assert_eq!(transform_brick([1, 2, 3], &p0), [9, 2, 3]);
        // o=2: 绕 +Y 转 180° -> (-X, +Y, -Z)，负轴减一
        let p2 = transform_params([0, 0, 0], 2);
        assert_eq!(transform_brick([0, 0, 0], &p2), [-1, 0, -1]);
        assert_eq!(transform_brick([1, 2, 3], &p2), [-2, 2, -4]);
    }

    #[test]
    fn fine_face_limit_inclusive(){
        assert_eq!(quads(&[1],1,6),Ok(6));
        assert_eq!(quads(&[1],1,5),Err("density_exceeded"));
    }

    #[test]
    fn fine_malformed_and_nonminimal(){
        let mut mixed=one(&[1,3,2,0,1,2]);mixed.extend([0x39;128]);
        assert!(compile(&mixed,&[1,2]).is_err());
        for brick in [&[0,0][..], &[0,2], &[0,1,0], &[1,2,1,0,0], &[1,2,2,0,1], &[1,2,1,0,1]]{
            let mut b=one(brick);
            if brick[0]==1 {b.extend([0;128]);}
            assert!(compile(&b,&[1]).is_err());
        }
        let b=one(&[0,1]);
        for ids in [&[0][..],&[1,1],&[2,1],&[1,2]]{assert!(compile(&b,ids).is_err());}
        for n in 0..b.len(){assert!(compile(&b[..n],&[1]).is_err());}
        let mut empty=b[..72].to_vec();empty[8]=0;
        assert!(compile(&empty,&[1]).is_err());
        let mut huge=b;huge.resize(65537,0);
        assert_eq!(compile(&huge,&[1]),Err("definition_bytes_limit"));
    }
}
