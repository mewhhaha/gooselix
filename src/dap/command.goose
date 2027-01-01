namespace dap;

enum BreakpointText { Condition, LogMessage }

enum Command {
    Launch, // from a template
    Start,
    Connect,
    Parameter,
    Evaluate,
    Continue,
    Pause,
    StepIn,
    StepOut,
    Next,
    Restart,
    Terminate,
    Threads,
    Frames,
    Variables,
    Exceptions { stop: bool },
    ToggleBreakpoint,
    PrepareBreakpoint { text: BreakpointText },
    EditBreakpoint { text: BreakpointText },
}
