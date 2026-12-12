//! A singly linked list over an `Arena`.

use arena::Arena;

/// The value a proc-macro expanded to.
pub const ANSWER: u32 = answer_macro::answer!();

/// The name `rustc_env` gave the crate at compile time.
pub const NAME: &str = env!("LIST_NAME");

struct Node {
    value: u32,
    next: Option<usize>,
}

/// A list of numbers, newest first.
pub struct List {
    nodes: Arena<Node>,
    head: Option<usize>,
}

impl List {
    /// An empty list.
    pub fn new() -> Self {
        Self {
            nodes: Arena::new(),
            head: None,
        }
    }

    /// Puts `value` at the front.
    pub fn push(&mut self, value: u32) {
        let next = self.head;
        self.head = Some(self.nodes.alloc(Node { value, next }));
    }

    /// The sum of the values.
    pub fn sum(&self) -> u32 {
        let mut sum = 0;
        let mut next = self.head;
        while let Some(index) = next {
            let node = self.nodes.get(index);
            sum += node.value;
            next = node.next;
        }
        sum
    }

    /// Whether the dependency was compiled for Miri.
    pub fn dependency_interpreted() -> bool {
        Arena::<Node>::interpreted()
    }
}

impl Default for List {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sums() {
        let mut list = List::new();
        list.push(ANSWER);
        list.push(8);
        assert_eq!(list.sum(), 50);
    }

    #[test]
    fn rustc_env_is_set() {
        assert_eq!(NAME, "a list");
    }

    /// `rust_test` runs this natively and `rust_miri_test` under Miri, where
    /// the dependency was compiled with `--cfg=miri` as well.
    #[test]
    fn dependency_matches() {
        assert_eq!(List::dependency_interpreted(), cfg!(miri));
    }
}
