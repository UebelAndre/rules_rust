//! A binary: Miri interprets it from `main`.

use list::List;

fn main() {
    let mut list = List::new();
    list.push(list::ANSWER);
    assert_eq!(list.sum(), 42);
    assert!(cfg!(miri), "this binary only runs under `rust_miri_test`");
    assert!(List::dependency_interpreted());
    println!("{}: {}", list::NAME, list.sum());
}
