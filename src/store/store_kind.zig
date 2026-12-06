//! Explicit comptime identity for core zecs storage primitives.
//!
//! Stores declare `pub const store_kind: StoreKind = ...;` and `pub const Elem = T;`
//! so `World`, `Schedule`, and `FullOwning` groups dispatch by explicit store identity rather than
//! duck-typing method names.

pub const StoreKind = enum {
    /// Per-entity component storage keyed by EntityIdType (e.g. SparseSet(T)).
    entity_store,
    /// World-level single-value storage (e.g. Singleton(T)).
    singleton,
};
