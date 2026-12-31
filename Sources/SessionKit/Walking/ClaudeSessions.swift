import Foundation
import Transport

/// What Claude Code says about itself, for a session's `status` field.
public enum ClaudeStatus: String, Equatable, Sendable {
    case busy
    case idle
    /// It asks the user something (a permission).
    case waiting
}

/// How walking mode reads what the agents say (ADR 0023): from Claude Code's own files on
/// the host, over an exec channel, with nothing installed there.
///
/// The screen cannot be the source: Claude Code draws full-screen, so a reply longer than
/// the pane is never on screen as a whole and is not in Zellij's scrollback either.
///
/// Checked against **Claude Code 2.1.325** and **2.1.358** on Linux. These files are not a documented
/// interface:
/// - `~/.claude/sessions/<pid>.json`, one line per running Claude Code: `sessionId`,
///   `status` (`busy`, `idle`, `waiting`, `shell`), rewritten when either changes (`/clear`
///   and `/resume` change the session id; the former ones are listed in `formerNames`).
/// - `~/.claude/projects/<directory>/<sessionId>.jsonl`, the conversation: one JSON
///   object per line, appended as each part of a reply is complete.
/// - `/proc/<pid>/environ` has `ZELLIJ_SESSION_NAME` and `ZELLIJ_PANE_ID` (the `4` of
///   `terminal_4`), which Zellij sets for everything it starts in a pane. That is how a
///   pane is matched to its Claude Code. Linux only.
public enum ClaudeSessionCommands {
    /// Follows the Claude Code of each of `panes` (`terminal_<n>`) until the channel is
    /// closed. Lines as `ClaudeFollowEvent` parses them.
    public static func follow(session: String, panes: [String]) -> String {
        ZellijPaneCommands.tiedToInput(["sh", "-c", followScript(session: session, panes: panes)])
    }

    /// Prints `C <n> <status>` for every pane of `session` that has a Claude Code.
    public static func discover(session: String) -> String {
        ZellijPaneCommands.wrap(["sh", "-c", discoverScript(session: session)])
    }

    /// The panes named by the output of `discover`.
    public static func parseDiscover(stdout: Data) -> Set<String> {
        var panes: Set<String> = []
        for line in String(decoding: stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "C", let number = Int(parts[1]), number >= 0 else { continue }
            panes.insert("terminal_\(number)")
        }
        return panes
    }

    /// Sets `p` (pane number), `f` (the process's session file) for each Claude Code of the
    /// Zellij session `$S` and runs `body`. A Claude Code started by another one (it has
    /// the same pane in its environment) is not the one on screen and is left out.
    private static func forEachProcess(_ body: String) -> String {
        """
        for f in "$HOME"/.claude/sessions/*.json; do
        pid=${f##*/}; pid=${pid%.json}
        case $pid in ''|*[!0-9]*) continue;; esac
        e=$( { tr '\\0' '\\n' <"/proc/$pid/environ"; } 2>/dev/null ) || continue
        x="$nl$e$nl"
        case $x in *"${nl}ZELLIJ_SESSION_NAME=$S$nl"*) ;; *) continue;; esac
        case $x in *"${nl}CLAUDE_CODE_CHILD_SESSION="*) continue;; esac
        case $x in *"${nl}ZELLIJ_PANE_ID="*) p=${x##*"${nl}ZELLIJ_PANE_ID="}; p=${p%%"$nl"*};; *) continue;; esac
        case $p in ''|*[!0-9]*) continue;; esac
        j=$(cat "$f" 2>/dev/null) || continue
        st=$(printf '%s\\n' "$j" | sed -n 's/.*"status":"\\([a-z_]*\\)".*/\\1/p' | head -n 1)
        \(body)
        done
        """
    }

    private static func preamble(session: String) -> String {
        "S=\(SSHShellQuoting.singleQuoted(session)); nl='\n'\n"
    }

    static func discoverScript(session: String) -> String {
        preamble(session: session) + forEachProcess(#"echo "C $p $st""#)
    }

    /// A loop, once a second:
    /// - `T <n> <line>`: a new line of the pane's conversation in which the agent speaks.
    ///   Only whole lines, and only from where the file ended when the pane was first
    ///   seen: what was said before the walk is not read out. A conversation that did not
    ///   exist yet when its session began (`/clear`) is read from its start.
    /// - `S <n> <status>`: the status, when it changes (and once at the start).
    /// - `X <n>`: no Claude Code in the pane (any more).
    ///
    /// The session id is the first in the file: the conversations the process had before
    /// (`formerNames`) follow with ids of their own.
    ///
    /// Lines of the conversation come before the status of the same round, so "idle"
    /// follows the words it ends.
    static func followScript(session: String, panes: [String]) -> String {
        let numbers = panes.compactMap { pane -> Int? in
            guard pane.hasPrefix("terminal_"), let number = Int(pane.dropFirst("terminal_".count)), number >= 0
            else { return nil }
            return number
        }
        let list = numbers.map(String.init).joined(separator: " ")
        let body = """
            case " $P " in *" $p "*) ;; *) continue;; esac
            sid=${j#*'"sessionId":"'}; sid=${sid%%'"'*}
            case $sid in ''|*[!0-9a-f-]*) continue;; esac
            eval "seen_$p=$n; osid=\\${sid_$p-}; file=\\${file_$p-}; off=\\${off_$p-0}; ost=\\${st_$p-}; fresh=\\${fresh_$p-0}"
            if [ "$sid" != "$osid" ] || [ -z "$file" ]; then
            file=$(ls "$HOME"/.claude/projects/*/"$sid".jsonl 2>/dev/null | head -n 1)
            if [ -n "$file" ]; then
            if [ "$fresh" = 1 ]; then off=0; else off=$(wc -c <"$file"); off=$((off+0)); fi
            fresh=0
            elif [ -n "$osid" ]; then fresh=1
            fi
            eval "sid_$p=\\$sid; file_$p=\\$file; fresh_$p=$fresh"
            fi
            if [ -n "$file" ]; then
            size=$(wc -c <"$file" 2>/dev/null) || size=$off
            size=$((size+0))
            if [ "$size" -lt "$off" ]; then off=$size; fi
            if [ "$size" -gt "$off" ]; then
            c=$(tail -c +$((off+1)) "$file" | head -c $((size-off)) | wc -l); c=$((c+0))
            if [ "$c" -gt 0 ]; then
            tail -c +$((off+1)) "$file" | head -n "$c" | grep '"type":"assistant"' | sed "s/^/T $p /"
            b=$(tail -c +$((off+1)) "$file" | head -n "$c" | wc -c); off=$((off+b))
            fi
            fi
            eval "off_$p=$off"
            fi
            if [ "$st" != "$ost" ]; then echo "S $p $st"; eval "st_$p=\\$st"; fi
            """
        return preamble(session: session)
            + "P=\(SSHShellQuoting.singleQuoted(list)); n=0\nwhile :; do\nn=$((n+1))\n"
            + forEachProcess(body)
            + """

            for p in $P; do
            eval "s=\\${seen_$p-0}; g=\\${gone_$p-0}"
            if [ "$s" = "$n" ]; then eval "gone_$p=0"
            elif [ "$g" = 0 ]; then echo "X $p"; eval "gone_$p=1; st_$p=; sid_$p=; file_$p=; fresh_$p=0"
            fi
            done
            sleep 1
            done
            """
    }
}

/// One line of `ClaudeSessionCommands.follow`.
public enum ClaudeFollowEvent: Equatable, Sendable {
    /// The agent said this (Markdown, as it wrote it).
    case said(pane: String, text: String)
    case status(pane: String, ClaudeStatus)
    /// No Claude Code in the pane (any more).
    case gone(pane: String)

    /// `nil` for a line that carries nothing to act on (a tool call, the agent's
    /// thinking, a subagent's words, a shell greeting): skipped, not an error.
    public static func parse(line: some StringProtocol) -> ClaudeFollowEvent? {
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let number = Int(parts[1]), number >= 0 else { return nil }
        let pane = "terminal_\(number)"
        switch parts[0] {
        case "X":
            return .gone(pane: pane)
        case "S":
            // A status this version does not know counts as working: the walk then waits
            // rather than opening the microphone into the agent's words.
            let word = parts.count > 2 ? String(parts[2]) : ""
            // The turn is over; a command the agent started in the background still runs.
            if word == "shell" { return .status(pane: pane, .idle) }
            return .status(pane: pane, ClaudeStatus(rawValue: word) ?? .busy)
        case "T":
            guard parts.count > 2, let text = spokenText(inEntry: parts[2]), !text.isEmpty else { return nil }
            return .said(pane: pane, text: text)
        default:
            return nil
        }
    }

    /// The text blocks of an `assistant` entry of the main conversation.
    static func spokenText(inEntry json: some StringProtocol) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              object["type"] as? String == "assistant",
              object["isSidechain"] as? Bool != true,
              let message = object["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]]
        else { return nil }
        let texts = content.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }
        return texts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
