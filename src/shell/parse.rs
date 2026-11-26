//! Bash syntax tree for permission checks: every simple command in a script,
//! wherever it sits (pipelines, `&&` lists, subshells, `if` bodies, command
//! and process substitutions), with its words unquoted. A hand-split command
//! line misses commands such as `echo $(rm x)` or `if true; then rm x; fi`.

use tree_sitter::{Node, Parser};

#[derive(Debug, Default)]
pub(crate) struct Script {
    pub commands: Vec<SimpleCommand>,
    /// The parser could not read part of the text (unsupported or broken
    /// syntax), so `commands` may be missing some.
    pub incomplete: bool,
    /// A redirection writes somewhere other than `/dev/null` or another
    /// file descriptor.
    pub writes_files: bool,
}

#[derive(Debug, Default)]
pub(crate) struct SimpleCommand {
    /// Leading `NAME=value` assignments, as written.
    pub assignments: Vec<String>,
    /// The command name followed by its arguments, unquoted.
    pub words: Vec<Word>,
    /// Heredoc or here-string text fed to the command's standard input.
    pub stdin: Option<String>,
}

#[derive(Debug)]
pub(crate) struct Word {
    pub text: String,
    /// No parameter, command or arithmetic expansion: the text is exactly
    /// what the command receives (globs aside).
    pub literal: bool,
}

impl SimpleCommand {
    pub fn texts(&self) -> Vec<String> {
        self.words.iter().map(|word| word.text.clone()).collect()
    }
}

pub(crate) fn parse(source: &str) -> Script {
    thread_local! {
        static PARSER: std::cell::RefCell<Option<Parser>> = const { std::cell::RefCell::new(None) };
    }
    let tree = PARSER.with(|cell| {
        let mut slot = cell.borrow_mut();
        if slot.is_none() {
            let mut parser = Parser::new();
            parser
                .set_language(&tree_sitter_bash::LANGUAGE.into())
                .ok()?;
            *slot = Some(parser);
        }
        slot.as_mut()?.parse(source, None)
    });
    let Some(tree) = tree else {
        return Script {
            incomplete: true,
            ..Script::default()
        };
    };
    let root = tree.root_node();
    let mut script = Script {
        incomplete: root.has_error(),
        ..Script::default()
    };
    collect(root, source.as_bytes(), &mut script);
    script
}

fn collect(node: Node, source: &[u8], script: &mut Script) {
    match node.kind() {
        "command" => script.commands.push(simple_command(node, source)),
        "redirected_statement" => {
            // A heredoc or here-string feeds the statement's own command.
            let stdin = stdin_text(node, source);
            let first = script.commands.len();
            let mut cursor = node.walk();
            for child in node.named_children(&mut cursor) {
                collect(child, source, script);
            }
            if let (Some(text), Some(command)) = (stdin, script.commands.get_mut(first)) {
                command.stdin.get_or_insert(text);
            }
            return;
        }
        "file_redirect" if redirect_writes_file(node, source) => script.writes_files = true,
        _ => {}
    }
    // Children of a command hold its substitutions, which are commands too.
    let mut cursor = node.walk();
    for child in node.named_children(&mut cursor) {
        collect(child, source, script);
    }
}

fn simple_command(node: Node, source: &[u8]) -> SimpleCommand {
    let mut command = SimpleCommand::default();
    let mut cursor = node.walk();
    for child in node.named_children(&mut cursor) {
        match child.kind() {
            "variable_assignment" if command.words.is_empty() => {
                command.assignments.push(text(child, source).to_owned());
            }
            "file_redirect" | "heredoc_redirect" | "herestring_redirect" => {
                if child.kind() == "herestring_redirect" {
                    command.stdin = herestring(child, source);
                }
            }
            "command_name" => match child.named_child(0) {
                Some(name) => command.words.push(word(name, source)),
                None => command.words.push(word(child, source)),
            },
            _ => command.words.push(word(child, source)),
        }
    }
    command
}

fn stdin_text(statement: Node, source: &[u8]) -> Option<String> {
    let mut cursor = statement.walk();
    for child in statement.children_by_field_name("redirect", &mut cursor) {
        match child.kind() {
            "heredoc_redirect" => {
                let mut inner = child.walk();
                if let Some(body) = child
                    .named_children(&mut inner)
                    .find(|part| part.kind() == "heredoc_body")
                {
                    return Some(text(body, source).to_owned());
                }
            }
            "herestring_redirect" => return herestring(child, source),
            _ => {}
        }
    }
    None
}

fn herestring(node: Node, source: &[u8]) -> Option<String> {
    node.named_child(0).map(|value| word(value, source).text)
}

fn redirect_writes_file(node: Node, source: &[u8]) -> bool {
    let operator = (0..node.child_count())
        .filter_map(|index| node.child(index))
        .find(|child| !child.is_named())
        .map(|child| text(child, source))
        .unwrap_or("");
    if !operator.contains('>') {
        return false;
    }
    let Some(destination) = node.child_by_field_name("destination") else {
        return true;
    };
    let target = word(destination, source);
    if !target.literal {
        return true;
    }
    let duplicates_descriptor = matches!(operator, ">&" | "<&")
        && (target.text == "-" || target.text.chars().all(|ch| ch.is_ascii_digit()));
    !(duplicates_descriptor || target.text == "/dev/null")
}

/// The value a word node passes to its command.
fn word(node: Node, source: &[u8]) -> Word {
    match node.kind() {
        "word" | "number" => Word {
            text: unescape(text(node, source)),
            literal: true,
        },
        "raw_string" => Word {
            text: strip_pair(text(node, source), "'", "'").to_owned(),
            literal: true,
        },
        "ansi_c_string" => Word {
            text: strip_pair(text(node, source), "$'", "'").to_owned(),
            literal: true,
        },
        "string" | "translated_string" | "concatenation" => {
            let mut value = String::new();
            let mut literal = true;
            let mut cursor = node.walk();
            for part in node.named_children(&mut cursor) {
                if part.kind() == "string_content" {
                    value.push_str(&unescape_double_quoted(text(part, source)));
                } else {
                    let inner = word(part, source);
                    literal &= inner.literal;
                    value.push_str(&inner.text);
                }
            }
            Word {
                text: value,
                literal,
            }
        }
        _ => Word {
            text: text(node, source).to_owned(),
            literal: false,
        },
    }
}

fn text<'a>(node: Node, source: &'a [u8]) -> &'a str {
    node.utf8_text(source).unwrap_or("")
}

fn strip_pair<'a>(value: &'a str, open: &str, close: &str) -> &'a str {
    value
        .strip_prefix(open)
        .and_then(|rest| rest.strip_suffix(close))
        .unwrap_or(value)
}

fn unescape(value: &str) -> String {
    let mut output = String::with_capacity(value.len());
    let mut chars = value.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            if let Some(next) = chars.next()
                && next != '\n'
            {
                output.push(next);
            }
        } else {
            output.push(ch);
        }
    }
    output
}

fn unescape_double_quoted(value: &str) -> String {
    let mut output = String::with_capacity(value.len());
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\\'
            && let Some(&next) = chars.peek()
            && matches!(next, '"' | '\\' | '$' | '`' | '\n')
        {
            chars.next();
            if next != '\n' {
                output.push(next);
            }
        } else {
            output.push(ch);
        }
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(source: &str) -> Vec<Vec<String>> {
        parse(source)
            .commands
            .iter()
            .map(SimpleCommand::texts)
            .collect()
    }

    #[test]
    fn finds_commands_hidden_from_a_plain_split() {
        assert_eq!(
            names("echo \"$(rm -rf x)\" && if true; then git 'com'mit -m \"a b\"; fi"),
            vec![
                vec!["echo".to_owned(), "$(rm -rf x)".to_owned()],
                vec!["rm".into(), "-rf".into(), "x".into()],
                vec!["true".into()],
                vec!["git".into(), "commit".into(), "-m".into(), "a b".into()],
            ]
        );
        let script = parse("bash <<'EOF'\nrm -rf build\nEOF\n");
        assert_eq!(
            script.commands[0].stdin.as_deref().map(str::trim),
            Some("rm -rf build")
        );
    }

    #[test]
    fn only_file_redirections_count_as_writes() {
        assert!(!parse("ls missing 2>/dev/null; cargo test 2>&1 | tail").writes_files);
        assert!(parse("git diff > patch.diff").writes_files);
        assert!(parse("echo x >> \"$HOME/.zshrc\"").writes_files);
    }
}
