//! An integer cast to a pointer, which `-Zmiri-strict-provenance` rejects.

fn main() {
    let value = 5_u8;
    let address = &raw const value as usize;
    let pointer = address as *const u8;
    assert_eq!(unsafe { *pointer }, 5);
}
