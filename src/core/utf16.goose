// Feed a single UTF-16 code unit. A high surrogate waits for the next
// unit. At EOF a remaining lead is incomplete. Invalid pairs emit U+FFFD
// and return false so strict document decoders can reject malformed input.
namespace hx;
import std;

fn utf16_unit(lead: i64&, unit: i64, out: u8[>..]&) -> bool {
    var valid = true;
    if lead >= 0 {
        let high = lead;
        lead = -1;
        if unit >= 0xdc00 && unit <= 0xdfff {
            push_utf8(out, 0x10000 + (high-0xd800)*1024 + unit-0xdc00);
            return true;
        }
        push_utf8(out, 0xfffd);
        valid = false;
    }
    if unit >= 0xd800 && unit <= 0xdbff { lead = unit; }
    else if unit >= 0xdc00 && unit <= 0xdfff {
        push_utf8(out, 0xfffd);
        valid = false;
    } else { push_utf8(out, unit); }
    return valid;
}
