/**
 * Port of shell_commands() and its helpers from hooks/skill-gates.pl.
 *
 * Parses a Bash command line into simple commands. Each command has:
 *  - words: { text, bare } — text is the word as the program gets it
 *    (quotes and escapes taken out); bare is the same word with "\0" for
 *    each quoted or escaped character, so a gate matching the bare words
 *    does not read quoted text as shell syntax.
 *  - writes: files its redirections write (2>&1 writes no file).
 *  - input: bodies of heredocs it reads, and here strings. Data for the
 *    command, not commands the shell runs.
 *  - expansions: names of expansions on it, in order — $HOME, ${...},
 *    $(...), $((...)), `...` — from unquoted and double-quoted text and
 *    from unquoted heredoc bodies.
 *
 * A command substitution, a process substitution, and each command inside
 * brackets is a command of its own; what a substitution prints adds
 * nothing to the word it is in. A # at the start of a word starts a
 * comment. The end of the text ends whatever is still open, so a command
 * the shell refuses is read as far as it goes.
 *
 * The Perl original compiles its patterns with `use re '/aasx'`: no /m,
 * so ^ is the start of the string only, and $ also matches before a
 * trailing newline (JS $ matches only at the very end — the one known
 * divergence, and only in patterns that end in $).
 */

export interface Word {
  /** The word as the program gets it, quotes and escapes taken out. */
  text: string;
  /** The same word with "\0" for each quoted or escaped character. */
  bare: string;
}

export interface ShellCommand {
  words: Word[];
  writes: string[];
  input: string[];
  expansions: string[];
}

interface Frame {
  kind: string; // '"', '$(', '`', or '('
  outer?: { simple: ShellCommand; word: Word | undefined; redirect: string | undefined };
}

interface Heredoc {
  reader: ShellCommand;
  end: string;
  expands: boolean;
}

interface Parse {
  text: string;
  pos: number;
  commands: ShellCommand[];
  frames: Frame[];
  heredocs: Heredoc[];
  simple: ShellCommand;
  word?: Word;
  redirect?: string;
}

const newSimple = (): ShellCommand => ({ words: [], writes: [], input: [], expansions: [] });

function expansionName(token: string): string {
  const names: Record<string, string> = { "$(": "$(...)", "$((": "$((...))", "`": "`...`", "${": "${...}" };
  return names[token] ?? token;
}

/** What follows a $ that expands a parameter: a name, a digit, a special
 *  parameter, or the brace of ${...}. */
const PARAMETER_TAIL_RX = /(?:[A-Za-z_]\w*|[0-9?#@*!$-]|\{)/y;
const WRITE_REDIRECT_RX = /^(?:>|>>|>\||&>|&>>|<>)$/;
const DESCRIPTOR_RX = /^(?:\d+|-)$/;
const HEREDOC_END_RX = /^[A-Za-z_][\w.-]*$/;

function shellFrame(parse: Parse): string {
  return parse.frames[parse.frames.length - 1]?.kind ?? "";
}

function shellAdd(parse: Parse, text: string, quoted: boolean) {
  parse.word ??= { text: "", bare: "" };
  parse.word.text += text;
  parse.word.bare += quoted ? "\0".repeat(text.length) : text;
}

function shellEndWord(parse: Parse) {
  const word = parse.word;
  if (word === undefined) return; // redirect stays pending, as in the Perl original
  delete parse.word;
  const op = parse.redirect;
  delete parse.redirect;
  const simple = parse.simple;
  if (op === undefined) {
    simple.words.push(word);
  } else if (WRITE_REDIRECT_RX.test(op) || (op === ">&" && !DESCRIPTOR_RX.test(word.text))) {
    simple.writes.push(word.text);
  } else if (/^<<-?$/.test(op) && HEREDOC_END_RX.test(word.text)) {
    parse.heredocs.push({ reader: simple, end: word.text, expands: word.bare === word.text });
  } else if (op === "<<<") {
    simple.input.push(word.text);
  }
}

function shellEndCommand(parse: Parse) {
  shellEndWord(parse);
  delete parse.redirect;
  const simple = parse.simple;
  if (simple.words.length || simple.writes.length || simple.expansions.length) parse.commands.push(simple);
  parse.simple = newSimple();
}

function shellRedirect(parse: Parse, op: string) {
  const word = parse.word;
  if (word !== undefined && /^\d+$/.test(word.bare)) delete parse.word; // 2> : descriptor, not a word
  else shellEndWord(parse);
  parse.redirect = op;
}

function shellOpen(parse: Parse, kind: string) {
  parse.frames.push({ kind, outer: { simple: parse.simple, word: parse.word, redirect: parse.redirect } });
  delete parse.word;
  delete parse.redirect;
  parse.simple = newSimple();
}

function shellSubstitute(parse: Parse, kind: string) {
  const arithmetic = kind === "$(" && parse.text[parse.pos] === "(";
  parse.simple.expansions.push(expansionName(arithmetic ? "$((" : kind));
  shellOpen(parse, kind);
}

function shellParameter(parse: Parse) {
  PARAMETER_TAIL_RX.lastIndex = parse.pos;
  const m = PARAMETER_TAIL_RX.exec(parse.text);
  if (m) parse.simple.expansions.push(expansionName("$" + m[0]));
}

function bodyExpansions(body: string): string[] {
  const names: string[] = [];
  // `\\.| (\$\(\(?|`) | \$($PARAMETER_TAIL_RX)` — an escaped char first.
  const rx = /(?:\\.)|(\$\(\(?|`)|\$([A-Za-z_]\w*|[0-9?#@*!$-]|\{)/g;
  let m: RegExpExecArray | null;
  while ((m = rx.exec(body)) !== null) {
    if (m[1] !== undefined) names.push(expansionName(m[1]));
    else if (m[2] !== undefined) names.push(expansionName("$" + m[2]));
  }
  return names;
}

function shellClose(parse: Parse) {
  shellEndCommand(parse);
  const frame = parse.frames.pop();
  if (frame?.outer) {
    parse.simple = frame.outer.simple;
    parse.word = frame.outer.word;
    parse.redirect = frame.outer.redirect;
  }
  shellAdd(parse, "", true); // starts the word around the substitution
}

function shellCloseBracket(parse: Parse) {
  const inFrame = shellFrame(parse);
  if (inFrame === "$(") return shellClose(parse);
  shellEndCommand(parse);
  if (inFrame === "(") parse.frames.pop();
}

function shellBodies(parse: Parse) {
  while (parse.heredocs.length) {
    const { reader, end, expands } = parse.heredocs.shift()!;
    let body = "";
    // Find the terminator line: ^[ \t]*<end>[ \t]*(?:\n|\z). The body is
    // everything before it, including the newline that precedes it.
    let at = parse.pos;
    let found = false;
    while (at <= parse.text.length) {
      const nl = parse.text.indexOf("\n", at);
      const line = parse.text.slice(at, nl === -1 ? parse.text.length : nl);
      if (new RegExp(`^[ \\t]*${escapeRegExp(end)}[ \\t]*$`).test(line)) {
        body = at === parse.pos ? "" : parse.text.slice(parse.pos, at);
        parse.pos = nl === -1 ? parse.text.length : nl + 1;
        found = true;
        break;
      }
      if (nl === -1) break;
      at = nl + 1;
    }
    if (!found) {
      body = parse.text.slice(parse.pos);
      parse.pos = parse.text.length;
    }
    reader.input.push(body);
    if (expands) reader.expansions.push(...bodyExpansions(body));
  }
}

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

// Token regexes, in the Perl original's order. Sticky (/y) so each match
// is anchored at parse.pos, like Perl's \G.
const SHELL_TOKEN_RX = /(?:\\\n|\\.|['"`]|\$\(|<\(|>\()|(?:&>>?|>>|>[|&]|<<<|<<-?|<[&>]|[<>])|(?:&&|\|\||;;|\|&|[;&|\n])|[()]|[ \t]+|[^ \t\n\r\f\v\\'"`$<>&|;()]+|./ys;
const QUOTED_TOKEN_RX = /(?:\\[\\"\$`\n]|["`]|\$\(|[^\\"\$`]+|.)/ys;

const isEscape = (token: string) => token.length === 2 && token[0] === "\\";

function shellToken(parse: Parse) {
  SHELL_TOKEN_RX.lastIndex = parse.pos;
  const m = SHELL_TOKEN_RX.exec(parse.text);
  if (!m) { parse.pos++; return; } // cannot fail with /s: the last
  // branch takes any character.  Advance anyway, so the loop ends.
  const token = m[0];
  parse.pos = SHELL_TOKEN_RX.lastIndex;

  switch (token) {
    case "\\\n":
      return;
    case "'": {
      // Consume up to the closing quote (or the end of the text).
      const end = parse.text.indexOf("'", parse.pos);
      const content = end === -1 ? parse.text.slice(parse.pos) : parse.text.slice(parse.pos, end);
      parse.pos = end === -1 ? parse.text.length : end + 1;
      return shellAdd(parse, content, true);
    }
    case '"':
      shellAdd(parse, "", true);
      parse.frames.push({ kind: '"' });
      return;
    case "`":
      return shellFrame(parse) === "`" ? shellClose(parse) : shellSubstitute(parse, "`");
    case "$":
      shellParameter(parse);
      return shellAdd(parse, "$", false);
    case "(":
      shellEndCommand(parse);
      parse.frames.push({ kind: "(" });
      return;
    case ")":
      return shellCloseBracket(parse);
    case "\n":
      shellEndCommand(parse);
      return shellBodies(parse);
    case "$(":
      return shellSubstitute(parse, "$(");
    case "<(":
    case ">(":
      return shellOpen(parse, "$(");
    case ";":
    case "&":
    case "|":
    case "&&":
    case "||":
    case ";;":
    case "|&":
      return shellEndCommand(parse);
    case ">":
    case ">>":
    case ">|":
    case ">&":
    case "&>":
    case "&>>":
    case "<":
    case "<<":
    case "<<-":
    case "<<<":
    case "<&":
    case "<>":
      return shellRedirect(parse, token);
  }
  if (isEscape(token)) return shellAdd(parse, token.slice(1), true);
  if (/^[ \t]/.test(token)) return shellEndWord(parse);
  if (parse.word === undefined && token.startsWith("#")) {
    const nl = parse.text.indexOf("\n", parse.pos);
    parse.pos = nl === -1 ? parse.text.length : nl;
    return;
  }
  return shellAdd(parse, token, false);
}

function shellQuotedToken(parse: Parse) {
  QUOTED_TOKEN_RX.lastIndex = parse.pos;
  const m = QUOTED_TOKEN_RX.exec(parse.text);
  if (!m) { parse.pos++; return; } // see shellToken: never stall
  const token = m[0];
  parse.pos = QUOTED_TOKEN_RX.lastIndex;

  if (token === '"') return parse.frames.pop();
  if (token === "$(" || token === "`") return shellSubstitute(parse, token);
  if (token === "$") shellParameter(parse);
  if (isEscape(token)) {
    const char = token.slice(1);
    return shellAdd(parse, char === "\n" ? "" : char, true);
  }
  return shellAdd(parse, token, true);
}

export function shellCommands(command: string): ShellCommand[] {
  const parse: Parse = { text: command, pos: 0, commands: [], frames: [], heredocs: [], simple: newSimple() };
  while (parse.pos < parse.text.length) {
    if (shellFrame(parse) === '"') shellQuotedToken(parse);
    else shellToken(parse);
  }
  while (parse.frames.length) {
    const frame = parse.frames[parse.frames.length - 1];
    if (frame.outer) shellClose(parse);
    else parse.frames.pop();
  }
  shellEndCommand(parse);
  return parse.commands;
}

/** The bare form of a command's words, joined with a space. */
export function bareText(words: Word[]): string {
  return words.map((w) => w.bare).join(" ");
}

/** The bare words of each command, one per line. */
export function bareCommand(command: string): string {
  return shellCommands(command)
    .map((c) => bareText(c.words))
    .join("\n");
}

/** The words of one command after the first match of `rx` against its
 *  bare text, or undefined when it does not match. */
export function wordsAfter(words: Word[], rx: RegExp): Word[] | undefined {
  const text = bareText(words);
  const m = rx.exec(text);
  if (!m) return undefined;
  let at = m.index + m[0].length;
  let i = 0;
  while (i < words.length && at > 0) {
    at -= words[i].bare.length + 1;
    i++;
  }
  return words.slice(i);
}
