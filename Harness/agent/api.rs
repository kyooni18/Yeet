//! Public request, outcome, and event types for the root agent coordinator.

use std::sync::{Arc, atomic::AtomicBool};

use serde_json::Value;

use crate::core::{ImageAttachment, ToolCall, Usage};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AgentRunOutcome {
    Completed,
    CompletedUnverified {
        reason: String,
    },
    /// The goal remains enabled and can be explicitly resumed without claiming success.
    GoalPaused {
        reason: String,
    },
    AutonomousIdle {
        reason: String,
    },
}

#[derive(Debug, Clone)]
pub enum AgentEvent {
    ModelAttemptStarted {
        diagnostics: Value,
    },
    ModelAttemptFinished(Value, Option<Usage>),
    Start,
    ReasoningStart,
    ProviderActivity {
        title: String,
        detail: Option<String>,
    },
    ReasoningDelta(String),
    ReasoningSummaryDelta(String),
    TextDelta(String),
    PromoteAssistantText(String),
    DiscardAssistantText(String),
    ToolCallDelta {
        index: usize,
        id: Option<String>,
        name: Option<String>,
        arguments_delta: Option<String>,
    },
    ToolCall {
        index: usize,
        call: ToolCall,
    },
    ToolExecutionStarted(ToolCall),
    ToolExecutionFinished {
        call: ToolCall,
        succeeded: bool,
        result: String,
        /// Unprojected structured tool output for native presentation, when the
        /// tool has a rich view and the payload is small enough to retain.
        raw: Option<String>,
    },
    /// Real partial output from a running tool; never synthesized.
    ToolProgress {
        call: ToolCall,
        result: String,
    },
    ToolExecutionSuppressed {
        call: ToolCall,
        reason: String,
    },
    AuxiliaryUsage {
        usage: Usage,
        already_counted_calls: u64,
    },
    GoalCheckpoint {
        epoch: u64,
        reason: String,
    },
    GoalJudge {
        passed: bool,
        reason: String,
    },
    GoalRetry {
        attempt: u32,
        delay_ms: u64,
        error: String,
    },
    Finished {
        reason: String,
        usage: Option<Usage>,
    },
}

pub struct AgentRunRequest<'a> {
    pub input: &'a str,
    pub images: Vec<ImageAttachment>,
    pub model: &'a str,
    pub reasoning_level: &'a str,
    pub attached_capabilities: Option<Vec<String>>,
    pub disabled_capabilities: Vec<String>,
    pub goal_mode: Arc<AtomicBool>,
    /// With goal_mode: retry transient API errors indefinitely and never pause
    /// for judge-reported blockers.
    pub infinite_goal: Arc<AtomicBool>,
    pub cancel: Arc<AtomicBool>,
    pub continuation: bool,
}

pub(super) struct AgentTurnRequest<'a> {
    pub input: &'a str,
    pub images: Vec<ImageAttachment>,
    pub model: &'a str,
    pub reasoning_level: &'a str,
    pub attached_capabilities: Option<Vec<String>>,
    pub cancel: &'a AtomicBool,
    pub continuation: bool,
    pub goal_retry_reason: Option<&'a str>,
}
