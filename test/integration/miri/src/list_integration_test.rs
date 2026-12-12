//! A test crate of its own, depending on `list`.

use list::List;

#[test]
fn sums() {
    let mut list = List::new();
    for value in 1..=4 {
        list.push(value);
    }
    assert_eq!(list.sum(), 10);
}

#[cfg(miri)]
#[test]
fn interpreted() {
    assert!(List::dependency_interpreted());
}

#[cfg(not(miri))]
#[test]
fn native() {
    assert!(!List::dependency_interpreted());
}
