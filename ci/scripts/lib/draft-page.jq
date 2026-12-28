# HTML page "AI Test Review" of ci/scripts/draft-page.sh: one AI draft, for people who never saw the pipeline.
# All text of the AI, the PR and the tools goes through h (never markup). No style="" (Jenkins blocks it), no JavaScript.
def h: tostring | @html;
def ar: gsub("->"; "→");
def clean: gsub("\\[(spec (positive|negative|edge) [0-9]+|baseline[a-z-]*)\\] *"; "") | ar;
def pill($c; $t): "<span class=\"pill \($c)\">\($t|h)</span>";
def code: "<code>\(h)</code>";
def many($n; $one; $more): "\($n) \(if $n == 1 then $one else $more end)";
def situation: . as $l | {"unset": "The setting is missing (removed from the values file)", "true": "true (switched on)", "false": "false (switched off)",
  "text-false": "The word \"false\" in quotes (text, not a real false)", "text-true": "The word \"true\" in quotes (text, not a real true)", "empty": "Empty value", "null": "Empty value (null)",
  "text": "Some other text, for example \"some-text\"", "text-special": "Text with spaces and a colon", "text-one": "The number 1 in quotes (text)", "zero": "The number 0", "one": "The number 1", "minus-one": "The number -1",
  "list-empty": "An empty list", "list-one": "A list with one entry", "list-two": "A list with two entries", "list-real": "A list with one real entry", "list-real-several": "A list with several real entries",
  "map-empty": "An empty group of settings", "map-one": "A group with one setting"}[.] // (if startswith("list-without-") then "A list entry without the field \(ltrimstr("list-without-"))" else null end);
def lines($t): [$t[] | .lines[]?];
def block($title; $l): if ($l | length) == 0 then "" else "<p><b>\($title)</b></p><pre>\($l[:40] | join("\n") | h)\(if ($l | length) > 40 then "\n… \(($l | length) - 40) more lines" else "" end)</pre>" end;

$rec[0] as $R | $spec[0] as $S | $ai[0] as $A | $val[0] as $V | $cases[0] as $C | $flaky[0] as $F
| $R.n as $n | "claude/ai-tests-pr-\($n)" as $branch
| ($V.summary // null) as $s
| ([$files[].tests | length] | add // 0) as $nt
| ($V.tests // []) as $vt
| [$vt[] | select(.status == "accepted")] as $acc | [$vt[] | select(.status == "rejected")] as $rej | [$vt[] | select(.status == "duplicate")] as $dup
| [$F.tests[]? | select(.status != "STABLE")] as $unst
| [$C.cases[]? | select(.required != false)] as $req
| [$req[] | select(.status == "missing" or .status == "partly" or .status == "skip-refused")] as $miss
| ([$found[0] | .. | objects | select(has("changed_by_pr") and has("inputs"))] | map({(.id): .}) | add // {}) as $fd
| [$V.promises[]? | select(.covered | not)] as $open
| [$V.mutations[]? | select(.status == "SURVIVED")] as $surv
| ($R.why | capture("(?<x>cases NOT CHECKED[^,]*)").x // "") as $nocases
| (($chart | capture("PR: +#[0-9]+ [^@]*@ (?<x>[0-9a-f]{40})").x) // "") as $now
| ($A.pr_head // "" | tostring) as $head
| ($now != "" and $now == $head) as $fresh
| ($R.cluster // "none") as $cl
| ([$cltxt | split("\n")[] | capture("^  (?<s>PROVED|FAILS ON PR|PASSES ON MAIN|DIFFERS ON MAIN|INVALID|SKIPPED|INCOMPLETE) +(?<id>[a-z0-9-]+) ") | {(.id): .s}] | add // {}) as $cst
# ---- what is wrong or missing, from the results themselves
| ([ (if ($speclog | length) > 0 then "<b>The list of promises is not usable.</b> The check says: \($speclog | split("\n") | map(select(. != "")) | join("; ") | h)" else empty end),
     (if ($rej | length) > 0 then "<b>\(many($rej | length; "test is"; "tests are") ) wrong.</b> See <a href=\"#tests\">New tests</a> for the reason." else empty end),
     (if ($unst | length) > 0 then "<b>\(many($unst | length; "test does"; "tests do")) not give a steady, good answer.</b> See <a href=\"#tests\">New tests</a>." else empty end),
     (if ($open | length) > 0 then "<b>\(many($open | length; "promise has"; "promises have")) no working test.</b> See <a href=\"#tests\">New tests</a>." else empty end),
     (if ($surv | length) > 0 then "<b>\(many($surv | length; "deliberate mistake was"; "deliberate mistakes were")) not noticed</b> by any test." else empty end),
     (if ($miss | length) > 0 then "<b>\(many($miss | length; "situation has"; "situations have")) no test.</b> See <a href=\"#missing\">Missing tests</a>." else empty end),
     (if ($C.unknown_skips // [] | length) > 0 then "<b>The AI skipped a situation that does not exist:</b> \($C.unknown_skips | join(", ") | h)" else empty end),
     (if $nocases != "" then "<b>We do not know if situations are missing.</b> That check could not finish: \($nocases | ltrimstr("cases NOT CHECKED") | h)" else empty end),
     (if ($V.errors // [] | length) > 0 then "<b>The test check had a problem:</b> \($V.errors | join("; ") | h)" else empty end),
     (if ($cl | IN("gaps", "broken", "todo")) then "<b>Real cluster:</b> \($R.cluster_text | h)" else empty end) ]) as $prob
| (($R.verdict == "READY") and (($prob | length) > 0 or $V == null or ($acc | length) == 0)) as $odd
| (if $odd then "ODD" else $R.verdict end) as $v
| ({READY: ["pass", "Ready to approve"], GAPS: ["review", "Works, but not complete"], BROKEN: ["fail", "Do not use yet: something is wrong"], CONFLICT: ["review", "Waiting for the developer"],
    REJECTED: ["fail", "Stopped by our safety rules"], SUPERSEDED: ["pass", "Not needed any more"], ODD: ["review", "The results do not fit together"]}[$v] // ["fail", "Could not be checked"]) as [$cls, $word]
| ($v | IN("READY", "GAPS", "BROKEN", "ODD")) as $tried
| ([$miss[] | select(.question)] | length) as $nq
| ($chart | [capture("conflicts with main in:\n(?<x>(    [^\n]+\n?)+)").x // "" | split("\n")[] | ltrimstr("    ") | select(. != "")]) as $cf
| (($chart | capture("It is (?<x>[0-9]+) commit").x) // "") as $behind
| "Delete the branch \($branch | code) on GitHub, then start Helm-PR-watch with <code>AGENT_REFIRE=\($n)</code>. The AI then writes new tests." as $new
| (if $v == "READY" then "All \(many($nt; "new test works"; "new tests work")), and nothing is missing."
   elif $v == "GAPS" then (if ($acc | length) == $nt and $nt > 0 then "All \(many($nt; "new test works"; "new tests work"))." else "\($acc | length) of \(many($nt; "new test works"; "new tests work"))." end) + " But something is missing or was not checked:"
   elif $v == "BROKEN" then "\($acc | length) of \(many($nt; "new test works"; "new tests work")). These problems must be solved first:"
   elif $v == "ODD" then "The check says \"ready\", but its own results show something else. Do not approve before somebody looked at it."
   elif $v == "CONFLICT" then "The \(many($nt; "new test"; "new tests")) could not be tried. This PR changes something that was also changed in the company's main version, so the two do not fit together yet."
   elif $v == "REJECTED" then "What the AI delivered is not allowed, so none of it was run. Its tests are not shown here."
   elif $v == "SUPERSEDED" then "QA already added reviewed tests for this PR. The AI's tests were not checked, because nobody needs them."
   else "A tool or network problem stopped the check. We know nothing about these tests yet, good or bad." end) as $lead
| (if ($prob | length) > 0 and $tried then "<ul>\($prob | map("<li>\(.)</li>") | join(""))</ul>" elif $v == "GAPS" or $v == "BROKEN" or $v == "REJECTED" or $v == "ODD" or $cls == "fail" then "<ul><li>The check says: \($R.why | h)</li></ul>" else "" end) as $why
| ([ (if $v == "READY" or $v == "GAPS" then
       (if ($miss | length) > 0 then "<b>QA</b> looks at the <a href=\"#missing\">missing tests</a> and adds them, or decides they are not needed.\(if $nq > 0 then " For \($nq) of them, ask the developer first what should happen." else "" end)" elif $v == "GAPS" then "<b>QA</b> looks at what is missing or was not checked (list above) and decides if it is needed." else empty end),
       "<b>QA</b> reads the <a href=\"#tests\">new tests</a> and the <a href=\"#notes\">AI's notes</a>.", "<b>QA</b> <a href=\"#approve\">approves the tests</a>. The tests then run by themselves."
     elif $v == "BROKEN" then "<b>QA</b> corrects the tests on their own computer and then approves them: the steps are under <a href=\"#approve\">Approval</a>.", "<b>Or:</b> \($new)"
     elif $v == "ODD" then "<b>The owner of this automation</b> looks at the build log.", "<b>Nobody approves</b> before that."
     elif $v == "CONFLICT" then "<b>The developer of <a href=\"\($pr)\">PR #\($n)</a></b> updates the PR with the latest main version\(if $behind != "" then " (it is \($behind) changes behind\(if ($cf | length) > 0 then "; the conflict is in \($cf | map(code) | join(", "))" else "" end))" else "" end).", "<b>QA</b> then starts Helm-AI-draft-check again with <code>DRAFT_PR=\($n)</code>."
     elif $v == "REJECTED" then "<b>Nobody uses these tests.</b>", "<b>QA:</b> \($new)"
     elif $v == "SUPERSEDED" then "<b>Nothing to do.</b> The branch \($branch | code) can be deleted."
     else "<b>Nothing to do at first:</b> the check on weekdays around 18:00 (India time) tries again by itself.", "<b>If it fails again,</b> the owner of this automation looks at the build log. By hand: start Helm-AI-draft-check with <code>DRAFT_PR=\($n)</code>." end) ]) as $todo
# ---- the same words for Slack ($want = "slack"): no markup of the page, text of others can neither link nor call people
| def plain: gsub("(?<w>See|under) <a href=\"#[a-z]+\">(?<x>[^<]*)</a>"; "\(.w) tab \"\(.x)\" on the page") | gsub("</?code>"; "`") | gsub("<[^>]*>"; "")
    | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&#39;"; "'") | gsub("&quot;"; "\"") | gsub("&amp;"; "&") | gsub("\\s+"; " ");
  def slack: plain | (if length > 300 then .[:300] + "…" else . end) | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
  ([$why | split("</li>")[] | slack | select(test("[^ ]"))]) as $points
| ([ "\({pass: ":large_green_circle:", review: ":large_yellow_circle:"}[$cls] // ":red_circle:") *PR #\($n): \($word[:1] | ascii_downcase)\($word[1:])*",
      ($lead | sub(" Its tests are not shown here\\."; "") | slack), ($points[:4][] | "• \(.)"), (if ($points | length) > 4 then "• and \(($points | length) - 4) more, see the page" else empty end),
      (if $cl == "ok" then "Also tried on a real, temporary cluster: it works there." else empty end),
      (if $S != null and $head != "" and $now != "" and ($fresh | not) then ":warning: The PR changed after the AI wrote these tests. They may miss the newer change."
       elif ($R.warn // "") != "" then ":warning: \($R.warn | h | slack)" else empty end),
      (if ($todo | length) == 1 then "*What to do now:* \($todo[0] | slack)" else "*What to do now:*", ($todo | to_entries[] | "\(.key + 1). \(.value | slack)") end),
      (if $v == "READY" or $v == "GAPS" then "Another message in this channel asks for the approval." elif $v == "BROKEN" or $v == "ODD" then empty else "Nobody has to approve anything now." end) ] | join("\n")) as $slack
| def row($q; $a; $c; $t): "<tr><td><b>\($q)</b></td><td>\($a)</td><td>\(pill($c; $t))</td></tr>";
  def yes($ok; $no): if $ok then ["pass", "Yes"] else ["review", $no] end;
  def r2($q; $a; $x): row($q; $a; $x[0]; $x[1]);
  ([ (if $v == "REJECTED" then row("Did the AI follow our safety rules?"; "No: \($R.why | h)"; "fail"; "No") elif $S != null then row("Did the AI follow our safety rules?"; "Yes, it only added test files. It did not touch the charts or our scripts."; "pass"; "Yes") else empty end),
     (if $S != null and $head != "" and $now != "" then r2("Are the tests made for the newest version of the PR?"; (if $fresh then "Yes, the PR has not changed since the AI wrote them." else "No, the PR changed after the AI wrote them. They may miss the newer change." end); yes($fresh; "No")) else empty end),
     (if $v == "CONFLICT" then row("Can the PR be tested?"; "No, it conflicts with the company's main version. All other checks wait for this."; "review"; "Not yet") else empty end),
     (if $s == null then (if $v == "SUPERSEDED" then empty else row("Do the tests work?"; "Not known. No test was tried, or its result is missing."; "skip"; "Not known") end) else
       (if $s.existing_active then r2("Are our existing tests untouched?"; (if $s.existing_weakened == 0 then "Yes, none was removed or switched off (\($s.existing_active.before) before, \($s.existing_active.after) after). They run against this PR in Helm-automation." else "\($s.existing_weakened) of our existing tests would check less than before." end); yes($s.existing_weakened == 0; "Look")) else empty end),
       r2("Does every promise of the PR have a test?"; "\($s.promises_covered) of \(many($s.promises; "promise has"; "promises have")) a working test."; yes($s.promises_covered == $s.promises; "Not all")),
       ($s.accepted_baseline_same as $b | r2("Do the tests really check this PR?"; (if ($rej | length) > 0 then "\($acc | length) do, \($rej | length) do not. The reasons are under <a href=\"#tests\">New tests</a>." elif $s.accepted == 0 then "There is no test to check." else "All \($s.accepted) pass with the PR. \($s.accepted - $b) fail without it, as they should.\(if $b > 0 then " \($b) \(if $b == 1 then "passes" else "pass" end) both times on purpose: \(if $b == 1 then "it checks" else "they check" end) that something stays as it was." else "" end)" end); (if ($rej | length) > 0 then ["fail", "\($rej | length) wrong"] elif $s.accepted == 0 then ["review", "No tests"] else ["pass", "Yes"] end))),
       (if $s.breaks > 0 then r2("Do the tests notice a mistake in the chart?"; "We damaged the PR's changes on purpose \(many($s.breaks; "time"; "times")). The tests noticed it \(many($s.breaks_caught; "time"; "times"))."; yes($s.breaks == $s.breaks_caught; "Not all")) else row("Do the tests notice a mistake in the chart?"; "There was nothing in this PR that could be damaged for this check."; "skip"; "Not tried") end) end),
     (if ($F.tests // [] | length) > 0 then r2("Do the tests always give the same answer?"; (if ($unst | length) == 0 then "Each test ran \($F.runs_alone) times alone and once with all other tests: same answer every time." else "\($unst | length) of \($F.tests | length) did not. See <a href=\"#tests\">New tests</a>." end); (if ($unst | length) == 0 then ["pass", "Yes"] else ["fail", "No"] end)) else empty end),
     (if $tried then (if $nocases != "" then row("Is every situation tested?"; "Not known, this check could not finish."; "review"; "Not known") elif ($req | length) > 0 then r2("Is every situation tested?"; (if ($miss | length) == 0 then "All \($req | length) situations have a test, or a reason why not." else "\(($req | length) - ($miss | length)) of \($req | length) situations are covered. <a href=\"#missing\">See the missing ones</a>." end); yes(($miss | length) == 0; "\($miss | length) missing")) elif ($R.why | contains("no cases")) then row("Is every situation tested?"; "This PR changes no setting, so there are no situations to try."; "pass"; "Yes") else empty end) else empty end),
     (if $tried then row("Was it tried on a real cluster?"; (if $cl == "ok" then "Yes, on a temporary cluster: \($R.cluster_text | h)." elif $cl == "none" then "No. The AI wrote no cluster test for this PR. The checks above only look at what the chart produces." else ($R.cluster_text | h) + "." end); ({ok: "pass", none: "skip", broken: "fail"}[$cl] // "review"); ({ok: "Yes", none: "Not tried", broken: "Wrong"}[$cl] // "Not finished")) else empty end) ]) as $rows
# ---- tab "New tests"
| ([$files[] | .file as $f | .tests[] | {file: $f, it: .}]) as $all
| def one: . as $t | ([$vt[] | select(.it == $t.it and (.file | endswith("/" + $t.file)))] | first) as $x | ([$unst[] | select(.it == $t.it and (.file | endswith("/" + $t.file)))] | first) as $u
    | "<tr><td><b>Test: \($t.it | clean | h)</b><small>" + (if $u != null then "\({FLAKY: "Sometimes passes, sometimes fails", FAILING: "Fails every time"}[$u.status] // "Did not run every time"): \($u.reason // "" | h)" elif $x == null then "Not tried yet." elif $x.status == "rejected" then "Why: \($x.reason | h)" elif $x.status == "duplicate" then "Not needed: \($x.reason | h)" elif $x.status != "accepted" then "No clear result." elif $x.baseline_same then "Passes with the PR and also without it, on purpose: this must stay as it was." else "Passes with the PR, fails without it." end)
    + "</small></td><td class=\"r\">" + (if $u != null then pill("fail"; "Not steady") elif $x == null then pill("skip"; "Not tried") elif $x.status == "accepted" then pill("pass"; "Works") elif $x.status == "rejected" then pill("fail"; "Wrong") elif $x.status == "duplicate" then pill("skip"; "Double") else pill("review"; "Not known") end) + "</td></tr>";
  def mine($k; $i): contains("[spec \($k) \($i)]");
  ([{k: "positive", t: "It must work"}, {k: "negative", t: "It must not happen"}, {k: "edge", t: "Special situations"}] | map(.k as $k | .t as $t | ($S.expected_behavior[$k]? // []) as $ps
     | if ($ps | length) == 0 then "" else "<h3>\($t)</h3>" + ([range($ps | length) as $i | [$all[] | select(.it | mine($k; $i + 1))] as $m | [$clusters[] | select(.it | mine($k; $i + 1))] as $cm
         | "<div class=\"item \(if any($open[]; .kind == $k and .n == $i + 1) then "review" elif $s != null and (($m | length) > 0) then "pass" else "" end)\"><p class=\"n\">Promise: \($ps[$i] | ar | h)</p><table>"
         + (if ($m + $cm | length) == 0 then "<tr><td>No test for this promise.</td></tr>" else ($m | map(one) | join("")) + ($cm | map("<tr><td><b>Test on a real cluster: \(.it | clean | h)</b><small>\({PROVED: "Passes with the PR, and main behaves as expected.", "FAILS ON PR": "Fails with the PR: a wrong test, or a bug in the chart.", "PASSES ON MAIN": "Passes without the PR too, so it proves nothing.", "DIFFERS ON MAIN": "Should be the same without the PR, but is not.", INVALID: "The test is written in a wrong format."}[$cst[.id] // ""] // "Not tried, or no clear result.")</small></td><td class=\"r\">\($cst[.id] as $c | if $c == "PROVED" then pill("pass"; "Works") elif $c == null or $c == "SKIPPED" or $c == "INCOMPLETE" then pill("skip"; "Not tried") else pill("fail"; "Wrong") end)</td></tr>") | join("")) end) + "</table></div>"] | join("")) end) | join("")) as $promises
| [$all[] | select(.it as $i | [("positive", "negative", "edge") as $k | range($S.expected_behavior[$k]? // [] | length) | . as $x | select($i | mine($k; $x + 1))] | length == 0)] as $rest
| ([$clusters[] | select(.it as $i | [("positive", "negative", "edge") as $k | range($S.expected_behavior[$k]? // [] | length) | . as $x | select($i | mine($k; $x + 1))] | length == 0)]) as $crest
| (($S != null) and ($v != "SUPERSEDED")) as $show
# ---- tab "Missing tests"
| def situ: . as $c | ($fd[$c.id].changed_by_pr // []) as $setups | ($setups[0].templates // []) as $tp
    | ($c.templates_missing // $c.templates_needed // []) as $need
    | [$tp[] | select(.template as $x | any($need[]; . as $y | $x | endswith("/" + $y)) or .template == "RENDER-FAILED")] as $show
    | ([$fd[$c.id].questions[]?.question | (capture("\\(case (?<x>[^)]+)\\)").x)?] | first) as $other
    | (if $other == null then [] else [($fd[$other].changed_by_pr[0].templates[]?) as $o | $o.lines[]? | select(startswith("+")) | . as $l | select(any($tp[] | select(.template == $o.template) | .lines[]?; . == $l) | not) | .[1:] | select(test("^\\s*(#|$)") | not)] end) as $only
    | "<div class=\"item review\"><p class=\"n\">\(($c.slugs[0] | situation) // $c.inputs[0] | h) \(if $c.question then pill("review"; "Ask the developer") else pill("known"; "Add a test") end)</p><p>Setting \($c.key | code) \(if $c.inputs == ["unset"] then "is not set, so the chart uses its own default" else "= \($c.inputs | join(" or ") | code)" end)</p>"
    + (if $c.status == "partly" then "<p>A test looks at this situation, but not at everything the PR changes in it.</p>" elif $c.status == "skip-refused" then "<p>The AI left this out, but here a person must decide.</p>" else "" end)
    + (if $c.question then "<p><b>Question for the developer:</b> \(if $other != null then "The chart treats this value differently with and without quotes. Is that intended, or should both do the same?" else "What should the chart do with this value? Today it does what is shown below." end) Write the test after the answer.</p>" else "<p>Check that the result below is right, then write a test for it.</p>" end)
    + block("What the PR adds in this situation today:"; [lines($show)[] | select(startswith("+")) | .[1:]]) + block("What the PR takes away in this situation today:"; [lines($show)[] | select(startswith("-")) | .[1:]])
    + (if any($show[]; .template == "RENDER-FAILED") then "<p><b>With this value the chart cannot be installed at all.</b></p>" else "" end)
    + block("Only the real value (without quotes) adds this too:"; $only)
    + (if ([$setups[].templates] | unique | length) > 1 then "<p class=\"note\">Shown for one example installation. Others differ a little; see <code>cases/cases.json</code> of this build.</p>" else "" end) + "</div>";
  (($req | length) > 0 and $tried) as $hascases
| [$req[] | select(.status == "covered")] as $cov | [$req[] | select(.status == "skipped")] as $skip
| ($v | IN("READY", "GAPS", "BROKEN")) as $canapprove
| [["overview", "Overview", ""], (if $show then ["tests", "New tests", (if ($rej + $unst | length) > 0 then "fail" elif ($open | length) > 0 then "review" else "" end)] else empty end), (if $hascases then ["missing", "Missing tests", (if ($miss | length) > 0 then "review" else "" end)] else empty end),
   (if $show then ["notes", "AI's notes", ""] else empty end), ["approve", "Approval", ""]] as $tabs
| ($tabs | map("body:has(#\(.[0]):target) nav a[href=\"#\(.[0])\"]") | join(",")) as $act
| ($cmds | split("\ngit add ")) as $cc
| ($build | capture("/(?<x>[0-9]+)/$").x // "") as $bn
| if $want == "slack" then $slack else "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>PR #\($n): \($word) – AI Test Review</title><link rel=\"stylesheet\" href=\"review.css\"><style>\($css)</style></head><body\(if $odd then " class=\"odd\"" else "" end)>",
  "<header class=\"mast\"><div class=\"wrap\">\($logo)<b>AI Test Review</b><span class=\"bn\"><b class=\"num\"><a href=\"\($pr | h)\">PR #\($n)</a> · \(if $bn == "" then "Local run" else "<a href=\"\($build | h)\">Build #\($bn)</a>" end)</b>\($date | h)</span></div></header>",
  "<nav><div class=\"wrap\"><div class=\"row\">\($tabs | map("<a href=\"#\(.[0])\">\(.[1])\(if .[2] != "" then "<i class=\"\(.[2])\"></i>" else "" end)</a>") | join(""))</div></div></nav><main class=\"wrap\">",
  "<section class=\"panel\" id=\"overview\"><h1>New tests written by AI for PR #\($n)</h1><p class=\"q\">Can we trust these tests, and is anything missing?</p>",
  "<div class=\"do \($cls)\"><p class=\"vd \($cls)\">\($word)</p><p class=\"lead\">\($lead)</p>\($why)",
  (if $tried then "<div class=\"nums\"><div class=\"pass\"><b>\($acc | length)</b><span>new tests work</span></div><div class=\"\(if ($rej | length) > 0 then "fail" else "" end)\"><b>\($rej | length)</b><span>new tests are wrong</span></div><div class=\"\(if ($miss | length) > 0 or $nocases != "" then "review" else "" end)\"><b>\(if $nocases != "" then "?" else ($miss | length) end)</b><span>situations have no test</span></div></div>" else "" end), "</div>",
  "<div class=\"grid\"><div class=\"card\"><h2>What to do now</h2><div><ol>\($todo | map("<li>\(.)</li>") | join(""))</ol>\(if ($v | IN("READY", "GAPS", "BROKEN", "ODD")) then "" else "<p><b>Nobody has to approve anything now.</b></p>" end)</div></div>",
  "<div class=\"card\"><h2>What this PR changes</h2><div>\(if $show then "<p class=\"lead\">\($S.title // "not written down" | ar | h)</p>" else "" end)<dl><dt>Pull request</dt><dd><a href=\"\($pr | h)\">PR #\($n)</a></dd>",
  (if $show then (if ($S.jira // "none" | tostring | test("^[A-Z][A-Z0-9]*-[0-9]+$")) then "<dt>Jira</dt><dd>\($S.jira | h)</dd>" else "" end) + "<dt>Chart</dt><dd>\([$S.charts[]?] | join(", ") | h)</dd>" + (([$S.values_keys // {} | .[]? | .[]?] | map(code) | join(", ")) as $k | if $k == "" then "" else "<dt>Settings</dt><dd>\($k)</dd>" end) else "" end),
  "</dl>\(if $show then "<p class=\"note\">Written by the AI from the PR. Please check that it is right.</p>" else "" end)</div></div>",
  (if ($rows | length) > 0 then "<div class=\"card wide\"><h2>What we checked</h2><div><table class=\"chk\">\($rows | join(""))</table></div></div>" else "" end), "</div>",
  "<h3>Where we are</h3><div class=\"flow\"><div><b>1. A PR changes a chart</b><small>done</small></div><div><b>2. The AI writes tests</b><small>done</small></div><div class=\"here\"><b>3. We check the AI's tests</b><small>this page</small></div><div><b>4. A person approves</b><small>\(if $v == "SUPERSEDED" then "QA already added tests" else "not yet" end)</small></div><div><b>5. The tests run</b><small>by themselves after 4</small></div></div>",
  "<div class=\"card words\"><h2>Words on this page</h2><div><dl>\([["PR", "Pull request: a change to our Helm charts that is not in the product yet"], ["Chart", "The package that installs our product in a customer's Kubernetes cluster"], ["Promise", "One sentence that says what the PR must do. The AI wrote the promises from the PR"], ["Setting", "A value the customer can set when installing the chart"], ["Situation", "One way a customer can write a setting, for example true, false or empty"], ["ClusterRole", "The list of things our product is allowed to do in the cluster"], ["ConfigMap", "The file in the cluster that holds our product's configuration"], ["Main version", "The current official version of the charts, without this PR"]] | map("<dt>\(.[0])</dt><dd>\(.[1] | h)</dd>") | join(""))</dl></div></div>",
  "<details class=\"run\"><summary>For the owner of this automation: what the check recorded</summary><pre>\($R.verdict | h): \($R.why | h)\(if ($R.cluster_text // "") != "" then ", \($R.cluster_text | h)" else "" end)\(if ($R.warn // "") != "" then "\nWarning: \($R.warn | h)" else "" end)</pre></details></section>",
  (if $show then "<section class=\"panel\" id=\"tests\"><h1>New tests (\($nt + ($clusters | length)))</h1><p class=\"q\"><b>Promise</b> = what the PR must do. <b>Test</b> = how we check it. The text left of the arrow (→) is the situation, the text right of it is what must happen.</p>\($promises)",
     (if ($rest + $crest | length) > 0 then "<h3>Tests that belong to no promise</h3><div class=\"item\"><table>\($rest | map(one) | join(""))\($crest | map("<tr><td><b>Test on a real cluster: \(.it | clean | h)</b></td><td class=\"r\">\(pill("review"; "Look"))</td></tr>") | join(""))</table></div>" else "" end),
     (if ($surv | length) > 0 then "<h3>Deliberate mistakes that no test noticed</h3><p class=\"note\">We changed these lines of the chart on purpose. Every test still passed.</p><pre>\($surv | map("\(.file) line \(.line): \(.change)") | join("\n") | h)</pre>" else "" end),
     "\([$files[], $clusters[]] | map("<details class=\"run\"><summary>Show \(.file | h) as code</summary><pre>\(.text | h)</pre></details>") | join(""))</section>" else empty end),
  (if $hascases then "<section class=\"panel\" id=\"missing\"><h1>Missing tests (\($miss | length))</h1><p class=\"q\">A customer can write a setting in different ways. We tried each way with and without the PR. \(if ($miss | length) > 0 then "These are the ways where the PR changes the result, but no test checks it." else "Every way where the PR changes the result has a test, or a reason why not." end)</p>\($miss | map(situ) | join(""))",
     (if ($cov | length) > 0 then "<h3>Situations that have a test</h3><table>\($cov | map("<tr><td><b>\((.slugs[0] | situation) // .inputs[0] | h)</b><small>Setting \(.key | code)</small></td><td>\(many(.covered_by | length; "test"; "tests"))</td><td class=\"r\">\(pill("pass"; "Tested"))</td></tr>") | join(""))</table>" else "" end),
     (if ($skip | length) > 0 then "<h3>Left out by the AI, with a reason</h3><p class=\"note\">Please check that you agree.</p><table>\($skip | map("<tr><td><b>\((.slugs[0] | situation) // .inputs[0] | h)</b><small>Setting \(.key | code)</small></td><td>\(.skip_reason | h)</td><td class=\"r\">\(pill("skip"; "Left out"))</td></tr>") | join(""))</table>" else "" end), "</section>" else empty end),
  (if $show then ([$A.notes[]?] as $nn | "<section class=\"panel\" id=\"notes\"><h1>Notes from the AI (\($nn | length))</h1><p class=\"q\">What the AI was not sure about, in its own words. These notes are technical. The AI wrote them <b>before</b> our checks, without running anything, so some may already be answered on the Overview.</p>\(if ($nn | length) == 0 then "<p>The AI wrote no notes.</p>" else "<div class=\"card\"><h2>The AI's own words</h2><div><ul>\($nn | map("<li>\(h)</li>") | join(""))</ul></div></div>" end)</section>") else empty end),
  "<section class=\"panel\" id=\"approve\"><h1>Approval</h1><p class=\"q\">Who approves, how often, and what happens if nobody does?</p><table class=\"side ask\">\([["Who can approve?", "Anyone in QA who can push to our repository. It does not have to be the same person every time."], ["How often?", "Once for each PR that has new AI tests. If the PR or the approved tests change later, the tests run again by themselves, without a new approval."], ["What needs no approval?", "The checks on this page, our existing tests, the nightly runs and all Slack messages. They run by themselves."], ["When do the approved tests run?", "About 2 minutes after the approval, if it comes within 90 minutes. Later approvals: at the next check, on weekdays around 09:00 (India time)."], ["What if nobody approves?", "Nothing breaks. The AI's tests are just not used. Slack asks up to three times, 30 minutes apart, and you can still approve later."], ["Why does a person have to approve?", "The AI writes the promises and the tests. If it misunderstood the PR, both can be wrong in the same way, and no automatic check would notice."]] | map("<tr><td><b>\(.[0])</b></td><td>\(.[1] | h)</td></tr>") | join(""))</table>",
  (if $canapprove then "<h3>How to approve</h3><p class=\"note\">For a person who works with git. A reply or an emoji in Slack does not approve anything.</p>" + (if $v == "BROKEN" then "<p class=\"warnbox\">Something is wrong with these tests. Approve only after step 3. Slack does not ask for this approval.</p>" else "" end)
     + "<div class=\"item\"><p class=\"n\">1. Read</p><p>Look at the new tests, the missing tests and the AI's notes.</p></div><div class=\"item\"><p class=\"n\">2. Get the tests</p><p>Put your name in the first line. Run this in a copy of our repository (\($fork | code)). Nothing is approved yet.</p><pre>\($cc[0] | h)</pre></div>"
     + "<div class=\"item\"><p class=\"n\">3. Add or correct tests\(if $v == "BROKEN" then "" else ", if needed" end)</p><p>Edit the files in \("ci/generated/pr-\($n)/" | code) on your computer. <b>Do not change the AI's branch on GitHub:</b> the check would then reject all of its tests.</p></div><div class=\"item\"><p class=\"n\">4. Approve</p><p>The last command approves the tests.</p><pre>\("git add " + $cc[1] | rtrimstr("\n") | h)</pre></div>"
   else "<div class=\"do \($cls)\"><p class=\"lead\"><b>\(if $v == "ODD" then "Do not approve now." else "Nothing to approve now." end)</b> \({CONFLICT: "The tests must first be tried, and that needs an updated PR.", REJECTED: "These tests may not be used.", SUPERSEDED: "QA already added tests for this PR.", ODD: "Somebody has to look at the results first."}[$v] // "The tests must first be checked.")</p></div>" end), "</section>",
  "</main><footer class=\"wrap\">Made by Helm-AI-draft-check\(if ($R.sha // "") != "" then " · tests in commit \($R.sha[0:7] | h)" else "" end)\(if $now != "" then " · PR at commit \($now[0:7])" else "" end)\(if $v == "REJECTED" or $v == "SUPERSEDED" or $S == null then "" else " · <a href=\"\($fork | h)/compare/helm-automation...\($branch)\">see the files on GitHub</a>" end)</footer></body></html>" end
