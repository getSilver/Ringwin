//! Reviewed build inventory, independent of actual static registrations.
const Definition = @import("native_definition.zig").Definition;

pub const definitions = [_]Definition{ .{
    .definition_identity = "a21994db11534bf5b193c5aa89000001",
    .name = "native_observer",
    .entrypoint = "native_observer",
    .algorithm_path = "src/strategy/native_observer.zig",
    .algorithm_sha256 = "e457372e519b84dcadaf4680a6a5aaf659bdfdfecb073ed9751e676ddda27c3c",
    .config_schema = .{
        .identity = "a21994db11534bf5b193c5aa89000002",
        .version = 1,
        .path = "share/ringwin/contracts/native_observer_config.json",
        .sha256 = "6cc78d28697631286be8a0d9726e5d7506f40cb734e79da39b183190003ac207",
    },
    .state_schema = .{
        .identity = "a21994db11534bf5b193c5aa89000003",
        .version = 1,
        .path = "share/ringwin/contracts/native_observer_state.json",
        .sha256 = "4902395836bd3917c1944b0c80be1b4a61e33cff2fe1b5e5aefbaef3fe6ed23d",
    },
    .compatibility = .{
        .native_api = 1,
        .canonical_schema = 20,
        .schema_registry = 51,
        .journal_schema = 53,
        .core_state_schema = 57,
    },
    .subscription = 19,
    .output = .none,
}, .{
    .definition_identity = "a21994db11534bf5b193c5aa89000010",
    .name = "native_book_pair",
    .entrypoint = "native_book_pair",
    .algorithm_path = "src/strategy/native_book_pair.zig",
    .algorithm_sha256 = "204b25286ea134e377cb8d4fab02de0067f76606bfbfa49731f5cc5f9eebc8aa",
    .config_schema = .{
        .identity = "a21994db11534bf5b193c5aa89000011",
        .version = 1,
        .path = "share/ringwin/contracts/native_book_pair_config.json",
        .sha256 = "1044ac2b8dd4c9c3bf30dc87dbab7f82c1d5a4ec39f084313f1c2e9df33d19af",
    },
    .state_schema = .{
        .identity = "a21994db11534bf5b193c5aa89000012",
        .version = 1,
        .path = "share/ringwin/contracts/native_book_pair_state.json",
        .sha256 = "100d98c0f6b34fe5cf5daee9617556ec65f4df444e6922e868cab05099105cf3",
    },
    .compatibility = .{
        .native_api = 1,
        .canonical_schema = 20,
        .schema_registry = 51,
        .journal_schema = 53,
        .core_state_schema = 57,
    },
    .subscription = 17,
    .output = .intent_group,
} };
