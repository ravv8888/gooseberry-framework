namespace home;

import gooseberry;

struct Hello { message: const u8[:] }

fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.json(Hello { message: str("Gooseberry, ", req.query("name", "world"), "!") });
}
