// helix-dap/src/lib.rs::ProgressState and client.rs::progress_*.
// Each session owns a progress map. Its strings are laid out as ID,
// title, message. Updates can replace the tail without copying a map.
namespace dap;

import dap.transport;
import platform.linux;

namespace msg = dap_types;

struct ProgressState {
    bytes: svc_pool::Span = svc_pool::Span {},
    title: i64 = 0,
    message: i64 = 0,
    present: bool = false,
    percentage: i64 = -1,
}

var progress_pool = slice_pool<ProgressState> {};
var progress_bytes = slice_pool<u8> {};

fn reset_progress(tasks: svc_pool::Span&) {
    for &task in svc_pool::view(progress_pool,tasks) { svc_pool::release(progress_bytes,task.bytes); }
    svc_pool::release(progress_pool,tasks);
}

fn progress_index(tasks: svc_pool::Span, id: const u8[:]) -> i64 {
    for task,i in svc_pool::view(progress_pool,tasks) {
        if task.title == id.len && svc_pool::view(progress_bytes,task.bytes)[..task.title] == id { return i; }
    }
    -1
}

struct ProgressEvent {
    id: const u8[:] = "",
    title: const u8[:] = "",
    message: const u8[:] = "",
    present: bool = false,
    percentage: i64 = -1,
}

// The typed DAP event can be a map or an exact sequence of its fields.
fn progress_field(body: json::WireNode?, name: const u8[:], pos: i64) -> json::WireNode? {
    if rpc::array(body) { return rpc::nth(body,pos); }
    json::member(body,name)
}

fn parse_progress(body: json::WireNode?, start: bool, end: bool, e: ProgressEvent&) -> bool {
    let count = if start { 6 } else if end { 2 } else { 3 };
    if rpc::array(body) && (rpc::nth(body,count-1) == null || rpc::nth(body,count) != null) { return false; }
    let id,ok = json::as_string(progress_field(body,"progressId",0));
    if !ok { return false; }
    e.id = id;
    if start {
        let title,valid = json::as_string(progress_field(body,"title",1));
        if !valid { return false; }
        e.title = title;
        let request .= progress_field(body,"requestId",2);
        let _,number = json::as_u64(request);
        if !number && rpc::nonnull(request) { return false; }
        let cancel .= progress_field(body,"cancellable",3);
        let _,boolean = json::as_bool(cancel);
        if !boolean && rpc::nonnull(cancel) { return false; }
    }
    let pos = if start { 4 } else { 1 };
    let message .= progress_field(body,"message",pos);
    let text,present = json::as_string(message);
    if !present && rpc::nonnull(message) { return false; }
    e.message = text;
    e.present = present;
    if !end {
        let value .= progress_field(body,"percentage",pos+1);
        if rpc::nonnull(value) {
            let percent,numeric = json::as_i64(value);
            if !numeric || percent < 0 || percent > 255 { return false; }
            e.percentage = percent;
        }
    }
    true
}

fn progress_status(task: ProgressState, end: bool, e: ProgressEvent, out: u8[>..]&, limit: i64) {
    let content = svc_pool::view(progress_bytes,task.bytes);
    let message = if end && e.present { e.message } else { content[task.message..] };
    if task.message-task.title+message.len+24 > limit { return; }
    format(out,"Debug: ",content[task.title..task.message]);
    if task.present || (end && e.present) { format(out," - ",message); }
    else if end { out.append(" finished"); }
    if !end && task.percentage >= 0 { format(out," (",task.percentage,"%)"); }
}

fn update_progress(tasks: svc_pool::Span&, name: const u8[:], body: json::WireNode?,
                   out: u8[>..]&, limit: i64) {
    let start = name == msg::ProgressStart;
    let end = name == msg::ProgressEnd;
    var e = ProgressEvent {};
    if !parse_progress(body,start,end,e) { return; }
    let i = progress_index(tasks,e.id);
    if i < 0 && !start { return; }
    var task = if i < 0 { ProgressState {} } else { svc_pool::view(progress_pool,tasks)[i] };
    if end {
        progress_status(task,true,e,out,limit);
        svc_pool::release(progress_bytes,task.bytes);
        svc_pool::view(progress_pool,tasks)[i] = svc_pool::view(progress_pool,tasks)[tasks.len-1];
        tasks.len--;
        return;
    }
    if i < 0 && !svc_pool::reserve(progress_pool,tasks,tasks.len+1,unix::document_limit()/64) { return; }
    if start {
        // Reusing an ID starts a fresh task, including absent fields.
        task.title = e.id.len;
        task.message = e.id.len + e.title.len;
        task.percentage = e.percentage;
    }
    if start || e.present {
        let size = task.message + e.message.len;
        if !svc_pool::reserve(progress_bytes,task.bytes,size,unix::document_limit()) { return; }
        task.bytes.len = size;
        let data = svc_pool::view(progress_bytes,task.bytes);
        if start {
            data[..task.title].move_from(e.id);
            data[task.title..task.message].move_from(e.title);
        }
        data[task.message..].move_from(e.message);
        task.present = e.present;
    }
    if e.percentage >= 0 { task.percentage = e.percentage; }
    if i < 0 { svc_pool::push(progress_pool,tasks,task); }
    else { svc_pool::view(progress_pool,tasks)[i] = task; }
    progress_status(task,false,e,out,limit);
}
