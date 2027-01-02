// Tables that give values a name, for text that is read once and then
// handled as the value.
struct Named<T> { name: const u8[:], value: T }

// Also whether the table knows the name. If not, the value is its first one.
fn named<T>(table: const Named<T>[:], name: const u8[:]) -> T, bool {
    for item in table { if item.name == name { return item.value, true; } }
    return table[0].value, false;
}

fn name_of<T>(table: const Named<T>[:], value: T) -> const u8[:] {
    for item in table { if item.value == value { return item.name; } }
    ""
}
