//! Reuse the fixed Host regexp engine for literals outside the native grammar.
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::{Read, Write},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const CACHE_LIMIT: usize = 512;
const OUTPUT_LIMIT: u64 = 160 * 1024;
const TIMEOUT: Duration = Duration::from_secs(5);

const TRANSLATOR: &str = include_str!("../compiler/ruby/host/node_modules/oniguruma-to-es/dist/index.min.js");
const PARSER: &str = include_str!("../compiler/ruby/host/node_modules/oniguruma-parser/dist/oniguruma-parser.min.js");
const OPERATIONS: &str = include_str!("../compiler/ruby/host/regexp-algorithms.mjs");
const PRECOMPILE: &str = include_str!("../compiler/ruby/host/regexp-precompile.mjs");
const PRECOMPILED_SERVICE: &str = include_str!("../compiler/ruby/host/regexp-precompiled-service.mjs");

#[derive(Clone, Debug)]
pub(crate) enum Answer {
    Test(bool),
    Search(Option<Vec<Option<[i64; 2]>>>),
}

#[derive(Clone, Serialize, PartialEq, Eq, Hash, Debug)]
pub(crate) struct Query {
    pub(crate) test: bool,
    pub(crate) verify_release: bool,
    pub(crate) pattern: String,
    pub(crate) flags: i64,
    pub(crate) subject: String,
    pub(crate) offset: i64,
}

#[derive(Clone, Default, Debug)]
pub(crate) struct Cache {
    node: Option<Option<std::ffi::OsString>>,
    queries: HashMap<Query, Option<Answer>>,
    metadata: HashMap<(Vec<u8>, i64), Option<Metadata>>,
}

pub(crate) type Definitions = HashMap<(Vec<u8>, i64), Metadata>;

#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub(crate) struct Metadata {
    pub(crate) options: i64,
    pub(crate) encoding: String,
    pub(crate) fixed: bool,
    pub(crate) names: Vec<String>,
    pub(crate) captures: indexmap::IndexMap<String, Vec<i64>>,
    definition: serde_json::Value,
}

impl Cache {
    fn node(&mut self) -> Option<&std::ffi::OsStr> {
        self.node.get_or_insert_with(|| {
            if let Some(configured) = std::env::var_os("CHIBURU_REGEXP_NODE") {
                return (!configured.is_empty()).then_some(configured);
            }
            std::env::split_paths(&std::env::var_os("PATH")?)
                .map(|dir| dir.join("node"))
                .find(|candidate| candidate.is_file())
                .map(|candidate| candidate.into_os_string())
        }).as_deref()
    }

    pub(crate) fn evaluate(&mut self, query: Query) -> Option<Answer> {
        if let Some(answer) = self.queries.get(&query) {
            return answer.clone();
        }
        let script = if query.verify_release { verified_match_script() } else { MATCH_SCRIPT };
        let bytes = run(self.node()?, &query, script);
        let answer = bytes.and_then(|bytes| read_match(&query, &bytes));
        if self.queries.len() == CACHE_LIMIT {
            self.queries.clear();
        }
        self.queries.insert(query, answer.clone());
        answer
    }

    pub(crate) fn metadata(&mut self, pattern: Vec<u8>, flags: i64) -> Option<Metadata> {
        // Preserve the WIT input limit when the metadata call can disappear.
        if pattern.len() > 1_048_576 - 12 || flags & !55 != 0 || flags & 48 == 48 {
            return None;
        }
        let key = (pattern, flags);
        if let Some(answer) = self.metadata.get(&key) {
            crate::load_hints::inputs::regexp(&key, answer.as_ref());
            return answer.clone();
        }
        let query = serde_json::json!({"pattern": crate::value::hex(&key.0), "flags": flags});
        let answer = self.node().and_then(|node| run(node, &query, metadata_script()))
            .and_then(|bytes| serde_json::from_slice::<Metadata>(&bytes).ok())
            .filter(|meta| meta.names.len() <= 4096 && meta.captures.len() <= 4096
                && meta.captures.values().all(|indices| indices.len() <= 4096));
        crate::load_hints::inputs::regexp(&key, answer.as_ref());
        self.metadata.insert(key, answer.clone());
        answer
    }

    // A skipped literal must still contribute its precompiled definition
    // to the host bundle. A failed replay must install no partial entries.
    pub(crate) fn restore(&mut self, required: &Definitions) -> bool {
        if required.iter().any(|(key, meta)| self.metadata.get(key).is_some_and(|old| old.as_ref() != Some(meta))) {
            return false;
        }
        for (key, meta) in required {
            self.metadata.entry(key.clone()).or_insert_with(|| Some(meta.clone()));
        }
        true
    }

    pub(crate) fn definitions(&self) -> Option<serde_json::Value> {
        let mut entries: Vec<_> = self.metadata.iter()
            .filter_map(|(key, value)| value.as_ref().map(|value| (key, value)))
            .collect();
        if entries.is_empty() {
            return None;
        }
        entries.sort_unstable_by(|(a, _), (b, _)| a.cmp(b));
        let patterns: Vec<_> = entries.into_iter().map(|((pattern, options), value)| serde_json::json!({
            "source_hex": crate::value::hex(pattern),
            "options": options,
            "definition": value.definition,
        })).collect();
        let sources: std::collections::BTreeMap<_, _> = [
            ("regexp-precompile.mjs", PRECOMPILE),
            ("regexp-precompiled-service.mjs", PRECOMPILED_SERVICE),
            ("regexp-algorithms.mjs", OPERATIONS),
            ("node_modules/oniguruma-to-es/dist/index.min.js", TRANSLATOR),
            ("node_modules/oniguruma-parser/dist/oniguruma-parser.min.js", PARSER),
        ].into_iter().map(|(name, source)| (name, format!("{:x}", Sha256::digest(source)))).collect();
        Some(serde_json::json!({"patterns": patterns, "sources": sources}))
    }
}

fn run(node: &std::ffi::OsStr, query: &impl Serialize, script: &'static str) -> Option<Vec<u8>> {
    let deadline = Instant::now() + TIMEOUT;
    let mut child = Command::new(node)
        .args(["--input-type=module", "-"])
        .env_remove("NODE_OPTIONS")
        .env_remove("NODE_PATH")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut input = child.stdin.take().expect("piped regexp input");
    let output = child.stdout.take().expect("piped regexp output");
    let request = serde_json::to_string(query).expect("regexp query has primitive fields");
    let writer = thread::spawn(move || {
        for bytes in [TRANSLATOR, "\n", PARSER, "\n", OPERATIONS, "\nconst input = ", &request, COMMON_SCRIPT, script] {
            input.write_all(bytes.as_bytes())?;
        }
        Ok::<_, std::io::Error>(())
    });
    let reader = thread::spawn(move || {
        let mut bytes = Vec::new();
        output.take(OUTPUT_LIMIT + 1).read_to_end(&mut bytes)?;
        Ok::<_, std::io::Error>(bytes)
    });
    let success = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.success(),
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(2)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break false;
            }
        }
    };
    let written = writer.join().ok()?.is_ok();
    let bytes = reader.join().ok()?.ok()?;
    if !success || !written || bytes.len() as u64 > OUTPUT_LIMIT {
        return None;
    }
    Some(bytes)
}

fn read_match(query: &Query, bytes: &[u8]) -> Option<Answer> {
    if query.test {
        return serde_json::from_slice(bytes).ok().map(Answer::Test);
    }
    let spans: Option<Vec<Option<[i64; 2]>>> = serde_json::from_slice(bytes).ok()?;
    if let Some(spans) = &spans {
        if spans.first().is_none_or(Option::is_none) || spans.len() > 4096
            || spans.iter().flatten().any(|[start, end]| {
                *start < 0 || start > end || *end as usize > query.subject.len() / 2
            })
        {
            return None;
        }
    }
    Some(Answer::Search(spans))
}

const COMMON_SCRIPT: &str = r#";
const decode = hex => new TextDecoder('utf-8', {fatal: true}).decode(Buffer.from(hex, 'hex'));
const operations = createRegexpOperations(
    () => OnigurumaToEs.toRegExpDetails, () => OnigurumaParser, () => OnigurumaToEs.EmulatedRegExp,
);
"#;

const MATCH_SCRIPT: &str = r#"
const operation = input.test ? operations.test : operations.search;
const result = operation(decode(input.pattern), input.flags, decode(input.subject), input.offset);
console.log(JSON.stringify(result));
"#;

// The public Ruby operation may be folded only if the packaged matcher and
// the reference Host return exactly the same visible captures or predicate.
fn verified_match_script() -> &'static str {
    static SCRIPT: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    SCRIPT.get_or_init(|| {
        let mut script = precompile_script();
        script.push_str(PRECOMPILED_SERVICE); // Node runs the probe as an ES module.
        script.push_str(r#"
const source = decode(input.pattern), subject = decode(input.subject);
const definitions = precompilePatterns({complete:true, patterns:[{source_hex:input.pattern, options:input.flags}]});
const service = createPrecompiledRegexpService(definitions);
const args = [source, input.flags, subject, input.offset];
const reference = input.test ? operations.test(...args) : operations.search(...args);
const result = input.test ? service.test(...args).ok : service.search(...args).ok;
const actual = input.test ? result : result?.map(span => span && [Number(span.start), Number(span.end)]) ?? null;
if (JSON.stringify(actual) !== JSON.stringify(reference)) throw Error('Regexp engines disagree');
console.log(JSON.stringify(actual));
"#);
        script
    })
}

fn precompile_script() -> String {
    let mut script = String::from(
        "const {toRegExpDetails, EmulatedRegExp} = OnigurumaToEs;\nconst {parse} = OnigurumaParser;\n",
    );
    for line in PRECOMPILE.lines().filter(|line| !line.starts_with("import ")) {
        script.push_str(line.strip_prefix("export ").unwrap_or(line));
        script.push('\n');
    }
    script
}

fn metadata_script() -> &'static str {
    static SCRIPT: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    SCRIPT.get_or_init(|| {
        let mut script = precompile_script();
        script.push_str(r#"
const [definition] = precompilePatterns({
    complete: true, patterns: [{source_hex: input.pattern, options: input.flags}],
});
const [, , , , [options, encoding, fixed, names, entries]] = definition;
console.log(JSON.stringify({options, encoding, fixed, names,
                            captures: Object.fromEntries(entries), definition}));
"#);
        script
    })
}

#[cfg(test)]
mod replay_tests {
    use super::*;

    #[test]
    fn reinstall_only_compatible_literal_definitions() {
        let mut cache = Cache::default();
        let meta = Metadata {
            options: 0, encoding: "UTF-8".into(), fixed: false,
            names: vec![], captures: Default::default(), definition: serde_json::json!({"source":"abc"}),
        };
        let first = (b"abc".to_vec(), 0);
        let mut needed = Definitions::from([(first.clone(), meta.clone())]);
        assert!(cache.restore(&needed));
        assert_eq!(cache.metadata(first.0.clone(), 0), Some(meta.clone()));
        needed.get_mut(&first).unwrap().fixed = true;
        needed.insert((b"other".to_vec(), 0), meta);
        assert!(!cache.restore(&needed));
        assert_eq!(cache.metadata.len(), 1);
    }
}
