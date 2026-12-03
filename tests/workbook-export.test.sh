#!/usr/bin/env bash
set -euo pipefail

test_root=$(mktemp -d)
trap 'rm -rf "$test_root"' EXIT
input="$test_root/normalized.csv"
output="$test_root/review.xlsx"
printf '%s\n' 'configuration_area,component_type,component,property,source_value,target_value,status,recommended_action' > "$input"
printf '%s\n' '"Metadata configuration","Object","components/Object/account.mdl","label","Account","Account UAT","Changed","Align target"' >> "$input"
printf '%s\n' '"Permission sets & access","Permission set","components/Permissionset/reviewer.mdl","__component__","present","present","Same","No action"' >> "$input"
printf '%s\n' '"Metadata configuration","Object","components/Object/site.mdl","label","Site","","Missing in target","Deploy to target"' >> "$input"
printf '%s\n' '"Metadata configuration","Object","components/Object/target_only.mdl","label","","Target only","Added in target","Review source"' >> "$input"

perl tools/create_comparison_workbook.pl "$input" "$output" Source Target '{"changed":1,"removed":1,"added":1,"same":1}'
test -s "$output"
workbook=$(unzip -p "$output" xl/workbook.xml)
grep -q 'name="Base"' <<<"$workbook"
grep -q 'name="Raw data"' <<<"$workbook"
grep -q 'name="Differences"' <<<"$workbook"
grep -q 'name="Missing in source"' <<<"$workbook"
grep -q 'name="Additional in source"' <<<"$workbook"
grep -q 'name="Object"' <<<"$workbook"
grep -q 'name="Permission set"' <<<"$workbook"
raw_sheet=$(unzip -p "$output" xl/worksheets/sheet2.xml)
base_sheet=$(unzip -p "$output" xl/worksheets/sheet1.xml)
object_sheet=$(unzip -p "$output" xl/worksheets/sheet8.xml)
grep -q '<autoFilter ref="A1:H5"' <<<"$raw_sheet"
grep -q '<autoFilter ref="A1:H4"' <<<"$object_sheet"
grep -q '<dataValidation type="list"' <<<"$base_sheet"
grep -q 'Missing in Source' <<<"$base_sheet"
grep -q 'Additional in Source' <<<"$base_sheet"
grep -q 'Open selected details' <<<"$base_sheet"
grep -q 'location="&apos;Object&apos;!A1"' <<<"$base_sheet"
echo 'workbook export tests passed'
