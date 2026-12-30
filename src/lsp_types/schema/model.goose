// Field and variant metadata shared by the generated LSP modules.
namespace protocol;
import lsp_types.schema.tags;

enum Form { Record, Union, Names, Scalar, Tagged }
enum Presence { Required, Skip, Nullable, Flatten, SkipEmpty, DefaultFalse, SkipFalse }

struct Field {
    key: const u8[:],
    tag: Tag,
    presence: Presence,
    many: bool,
}

let NO_FIELDS: Field[0] = [];
let NO_NAMES: const u8[:][0] = [];

struct Definition {
    form: Form,
    fields: const Field[:] = NO_FIELDS[..],
    names: const u8[:][:] = NO_NAMES[..],
    discriminator: const u8[:] = "",
    object_only: bool = false,
}
