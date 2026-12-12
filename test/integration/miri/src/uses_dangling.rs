//! The undefined behavior is in a dependency.

fn main() {
    println!("{}", dangling::read_dangling());
}
