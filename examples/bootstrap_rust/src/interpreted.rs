//! A fixed-capacity stack over uninitialized storage: the sort of code whose
//! mistakes compile, usually pass their tests, and are what Miri finds.

use std::mem::MaybeUninit;

/// A stack of up to `N` values, stored inline.
pub struct Stack<T, const N: usize> {
    values: [MaybeUninit<T>; N],
    len: usize,
}

impl<T, const N: usize> Stack<T, N> {
    /// An empty stack.
    pub fn new() -> Self {
        Self {
            values: [const { MaybeUninit::uninit() }; N],
            len: 0,
        }
    }

    /// Pushes `value`, or hands it back when the stack is full.
    pub fn push(&mut self, value: T) -> Result<(), T> {
        if self.len == N {
            return Err(value);
        }
        // SAFETY: `len < N`, so the slot is in bounds, and it holds no value.
        unsafe { self.values.as_mut_ptr().add(self.len).cast::<T>().write(value) };
        self.len += 1;
        Ok(())
    }

    /// Pops the value pushed last.
    pub fn pop(&mut self) -> Option<T> {
        if self.len == 0 {
            return None;
        }
        self.len -= 1;
        // SAFETY: the slot was written by `push` and is not read again.
        Some(unsafe { self.values.as_ptr().add(self.len).cast::<T>().read() })
    }
}

impl<T, const N: usize> Default for Stack<T, N> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T, const N: usize> Drop for Stack<T, N> {
    fn drop(&mut self) {
        while self.pop().is_some() {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pops_in_reverse() {
        let mut stack = Stack::<String, 2>::new();
        assert_eq!(stack.push("a".to_owned()), Ok(()));
        assert_eq!(stack.push("b".to_owned()), Ok(()));
        assert_eq!(stack.push("c".to_owned()), Err("c".to_owned()));
        assert_eq!(stack.pop().as_deref(), Some("b"));
        assert_eq!(stack.pop().as_deref(), Some("a"));
        assert_eq!(stack.pop(), None);
    }

    #[test]
    fn drops_what_is_left() {
        let mut stack = Stack::<Box<u32>, 4>::new();
        stack.push(Box::new(1)).unwrap();
        stack.push(Box::new(2)).unwrap();
    }

    #[test]
    fn interpreted_by_miri() {
        // `rust_test` runs this natively and `rust_miri_test` under Miri.
        if cfg!(miri) {
            println!("running under Miri");
        }
    }
}
