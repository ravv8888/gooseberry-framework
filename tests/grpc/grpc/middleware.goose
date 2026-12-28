namespace grpc_middleware;

import gooseberry;

fn before(call: gooseberry::Call&) {
    if gooseberry::header(call, "x-deny").len > 0 { gooseberry::fail(401, "who are you?"); }
}
