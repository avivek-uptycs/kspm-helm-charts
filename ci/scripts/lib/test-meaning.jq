# =============================================================================
# test-meaning.jq – plan piece 5 (validator): what a helm-unittest test case MEANS, independent of how it is
# written. Used to find duplicates (check 7) and weakened existing tests (check 8) – both compare meaning, not
# file names, key order, quoting or "a.b: 1" vs "a: {b: 1}".
#
# Input: one suite (helm-unittest YAML as JSON). Arguments:
#   $vf     {"<path as written in the suite>": <values file content>}  (values files the suite / cases name,
#           read by the caller relative to the suite file; a missing file is {"__missing__": "<path>"})
#   $file   the suite's file name (for the output)
# Output: [{file, it, skip, inputs, asserts}] one per test case, where
#   inputs  = {templates (sorted, without "templates/"), values (one flat map "a.b.c" -> value, as helm-unittest
#             merges: every values file first – suite, then case – then set – suite, then case; later wins: a
#             suite set beats a case's values file, checked with helm unittest 2026-12-22), release, capabilities,
#             kubernetesProvider, chart, documentIndex, documentSelector}
#   asserts = sorted unique list of {type, not, template, documentIndex, documentSelector, params}
#             (params.path normalised: a["b"] -> a.b, leading dot dropped)
#   skip    = the case or the whole suite is skipped
# Strength of an assert type (check 8: a weaker type on the same target = loosened): lib/test-meaning-rank.jq.
# =============================================================================
def flat($pre):
  if (type == "object") and (length > 0) then (to_entries[] | .key as $k | .value | flat($pre + [$k]))
  else {key: ($pre | join(".")), value: .} end;
def flatmap: if . == null then {} else [flat([])] | from_entries end;
def tpl: if . == null then null else sub("^templates/"; "") end;
def normpath: if type == "string" then gsub("\\[\"(?<k>[A-Za-z0-9_.-]+)\"\\]"; ".\(.k)") | sub("^\\."; "") else . end;
def normparams: if type == "object" then (if has("path") then .path |= normpath else . end) else . end;
def asserttype: (keys - ["not", "template", "documentIndex", "documentSelector", "any"])[0];
def valuesof($list): [($list // [])[] | ($vf[.] // {"__missing__": .}) | flatmap] | add // {};

. as $s
| (($s.templates // (if $s.template then [$s.template] else [] end)) | map(tpl)) as $stpl
| [ ($s.tests // [])[] | . as $c
    | (($c.templates // (if $c.template then [$c.template] else null end)) | if . == null then null else map(tpl) end // $stpl | sort) as $tpls
    | (if ($tpls | length) == 1 then $tpls[0] else null end) as $deftpl
    | ($c.documentIndex // $s.documentIndex) as $di | ($c.documentSelector // $s.documentSelector) as $ds
    | {file: $file, it: $c.it, skip: (($c | has("skip")) or ($s | has("skip"))),
       inputs: {templates: $tpls,
                values: (valuesof($s.values) + valuesof($c.values) + ($s.set | flatmap) + ($c.set | flatmap)),
                release: (($s.release // {}) * ($c.release // {})), capabilities: (($s.capabilities // {}) * ($c.capabilities // {})),
                kubernetesProvider: ($c.kubernetesProvider // $s.kubernetesProvider), chart: (($s.chart // {}) * ($c.chart // {})),
                documentIndex: $di, documentSelector: $ds},
       asserts: ([($c.asserts // [])[] | asserttype as $t
                  | {type: $t, not: (.not // false), template: ((.template | tpl) // $deftpl),
                     documentIndex: (.documentIndex // null), documentSelector: (.documentSelector // null),
                     params: (.[$t] | normparams)}] | unique)} ]
