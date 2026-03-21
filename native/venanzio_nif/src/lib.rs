mod capture;
mod encode;
mod input;

use rustler::{Env, Term};

fn load(env: Env, _info: Term) -> bool {
    encode::load(env);
    true
}

rustler::init!("Elixir.Venanzio.NIF.Rustler", load = load);
