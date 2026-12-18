# test-meaning-rank.jq – plan piece 5 (validator, check 8): how strong an assert type is. 3 = exact value,
# 2 = partial (contains, regex, subset), 1 = presence only (exists, isKind ...). Unknown types count as 2.
# An existing test whose assert on the same target becomes a lower rank was LOOSENED.
def rank: {"equal": 3, "equalRaw": 3, "notEqual": 3, "notEqualRaw": 3, "matchSnapshot": 3, "matchSnapshotRaw": 3,
           "lengthEqual": 3, "hasDocuments": 3,
           "contains": 2, "notContains": 2, "isSubset": 2, "isNotSubset": 2, "matchRegex": 2, "notMatchRegex": 2,
           "matchRegexRaw": 2, "notMatchRegexRaw": 2, "containsDocument": 2, "isType": 2, "failedTemplate": 2,
           "exists": 1, "notExists": 1, "isNull": 1, "isNotNull": 1, "isEmpty": 1, "isNotEmpty": 1,
           "isNullOrEmpty": 1, "isNotNullOrEmpty": 1, "isKind": 1, "isAPIVersion": 1, "notFailedTemplate": 1}[.] // 2;
