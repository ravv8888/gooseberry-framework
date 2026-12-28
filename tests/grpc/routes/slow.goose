// Takes its time, as a handler that waits for a database does.
namespace slow;

import gooseberry;
import os;

fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    sleep_ms(req.query_int("ms", 0));
    res.text("slow");
}
