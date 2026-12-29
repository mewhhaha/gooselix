; Literal scopes for editing the Goose sources of this port.
["import" "namespace"] @keyword.control.import
["fn" "coro"] @keyword.function
["if" "else" "guard" "match"] @keyword.control.conditional
["for" "in" "while" "loop"] @keyword.control.repeat
["return" "continue" "break" "yield" "resume" "from"] @keyword.control.return
["let" "var" "const"] @keyword.storage
["struct" "enum" "root"] @keyword.storage.type
["recursive" "linear" "trusted" "extern" "checkfree"] @keyword.storage.modifier
["as" "take" "replace"] @keyword.operator
["true" "false"] @constant.builtin.boolean
"null" @constant.builtin
["i8" "i16" "i32" "i64" "u8" "u16" "u32" "u64" "f32" "f64" "bool" "varint"] @type.builtin
["print" "format" "assert" "embed_file" "same" "has_default"] @function.builtin
