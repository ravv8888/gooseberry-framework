namespace echo;
import gooseberry;

struct Point { x: f64, y: f64 = 1.5 }
struct Input {
    name:  const u8[:],
    small: u8    = 7,
    int:   i32   = 0,
    big:   i64   = 0,
    flag:  bool  = false,
    at:    Point = Point { 0.0, 0.0 },
}
struct Output {
    name: const u8[:], small: u8, int: i32, big: i64, flag: bool, at: Point,
    list: i64[], words: u8[..8][..3], points: Point[..2], none: i64[], nan: f64, single: f32,
}

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = req.body_json<Input>();
    res.json(Output {
        name: i.name, small: i.small, int: i.int, big: i.big, flag: i.flag, at: i.at,
        list: [1, -2, 3], words: ["a\"b", "ż"], points: [i.at], none: [], nan: 0.0 / 0.0, single: 0.1,
    });
}

// The size of a body of any kind.
fn put(req: gooseberry::Req&, res: gooseberry::Res&) { res.text(str(req.body.len)); }
