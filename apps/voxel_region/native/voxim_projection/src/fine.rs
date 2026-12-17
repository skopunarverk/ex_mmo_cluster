//! VXPD 精细叶的有界纯编译。局部码 0 为空气，非零码按正式材质升序。
use rustler::{Binary,Atom};
rustler::atoms!{invalid_definition,definition_bytes_limit,density_exceeded}
const BAD:&str="invalid_definition";
type Summary=(Vec<u32>,Vec<u16>,[u32;3]);

/// 已由所属目录核对正式材质身份，返回按叶表排序的体积与按置位排序的代理。
#[rustler::nif(schedule="DirtyCpu")]
fn compile_fine(raw:Binary,ids:Vec<u16>)->Result<(Vec<u32>,Vec<u16>,(u32,u32,u32)),Atom>{
    compile(raw.as_slice(),&ids).map(|(counts,reps,[a,b,c])|(counts,reps,(a,b,c))).map_err(|e|match e {
        "definition_bytes_limit"=>definition_bytes_limit(),
        "density_exceeded"=>density_exceeded(),
        _=>invalid_definition(),
    })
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
    if raw.len()<74 || &raw[..8]!=b"VXB1\x40\x08\x01\x00" || ids.is_empty() || ids.len()>255 ||
       ids[0]==0 || ids.windows(2).any(|v|v[0]>=v[1]) {return Err(BAD)}
    let mut src=&raw[72..];
    let mut counts=vec![0u32;ids.len()];
    let mut reps=Vec::new();
    let mut full=vec![0u8;64*64*64];
    let mut half=vec![0u8;32*32*32];
    let mut coarse=[0u8;512];
    for (i,brick) in coarse.iter_mut().enumerate(){
        if raw[8+i/8]&(1<<(i%8))==0{continue}
        let cells=decode_brick(&mut src,ids.len())?;
        *brick=mode(cells.iter().copied());
        reps.push(ids[usize::from(*brick)-1]);
        let (x,y,z)=(i%8,i/8%8,i/64);
        for (j,&m) in cells.iter().enumerate(){
            if m!=0{
                counts[usize::from(m)-1]+=1;
                full[index(x*8+j%8,y*8+j/8%8,z*8+j/64,64)]=m;
            }
        }
        for j in 0..64{
            let (a,b,c)=(j%4,j/4%4,j/16);
            let start=index(2*a,2*b,2*c,8);
            half[index(x*4+a,y*4+b,z*4+c,32)]=mode([0,1,8,9,64,65,72,73].into_iter().map(|d|cells[start+d]));
        }
    }
    if !src.is_empty() || counts.contains(&0){return Err(BAD)}
    if ids.len()>16{return Err("density_exceeded")}
    Ok((counts,reps,[quads(&full,64,16000)?,quads(&half,32,8000)?,quads(&coarse,8,3072)?]))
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
        assert_eq!(a, (vec![512], vec![11], [6,6,6]));
        let mut b=one(&[1,2,1,1,2]);
        b.extend([0xf0;64]);
        let a=compile(&b,&[1,65]).unwrap();
        assert_eq!(a.1, [1]);
        // 两材质相邻只保留外表面，AO 不分裂平面。
        assert_eq!(a.2, [10,10,6]);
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
