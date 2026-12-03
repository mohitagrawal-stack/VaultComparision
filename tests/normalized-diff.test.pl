#!/usr/bin/env perl
use strict;
use warnings;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Cwd qw(getcwd);

my $root=tempdir(CLEANUP=>1);
$ENV{VAULT_PARITY_ROOT}=$root;
$ENV{VAULT_PARITY_TEST_LIB}=1;
do "$FindBin::Bin/../server.pl" or die "Unable to load server helpers: $@ $!";
$SIG{CHLD}='DEFAULT';

my $saved=save_successful_environment({connection_role=>'sit',name=>'SIT',url=>'https://sit.example.veevavault.com/',username=>'integration.user',password=>'never-save-this'});
die 'Successful connection details were not saved' unless @$saved == 1 && $saved->[0]{name} eq 'SIT' && $saved->[0]{username} eq 'integration.user';
die 'Saved connection contains a credential' if exists $saved->[0]{password} || encode_json($saved->[0]) =~ /never-save-this/;
my $updated=save_successful_environment({connection_role=>'sit',name=>'SIT refreshed',url=>'https://sit.example.veevavault.com',username=>'integration.user'});
die 'Saved connection was not de-duplicated' unless @$updated == 1 && $updated->[0]{name} eq 'SIT refreshed';
for my $number(1..6){save_successful_environment({connection_role=>'uat',name=>"UAT $number",url=>"https://uat-$number.example.veevavault.com",username=>"integration.$number"});}
my $limited=saved_environments();
die 'Saved connections did not retain only the five most recent entries' unless @$limited == 5 && $limited->[0]{name} eq 'UAT 6';
die 'Invalid saved connection role was accepted' if defined save_successful_environment({connection_role=>'invalid',name=>'Invalid',url=>'https://invalid.example.veevavault.com',username=>'invalid'});
open my $saved_file,'>',"$root/.vault-parity-data/saved-environments.json" or die $!;
print $saved_file encode_json([{id=>'safe',role=>'sit',name=>'Sanitized',url=>'https://safe.example.veevavault.com',username=>'safe.user',password=>'must-not-leak',token=>'must-not-leak'}]);
close $saved_file;
my $sanitized=saved_environments();
die 'Saved environment API model leaked secret fields' if exists $sanitized->[0]{password} || exists $sanitized->[0]{token};
die 'Legacy DX artifact filename was not mapped to the logical download name' unless logical_artifact_name({stored=>'dx-file-diff.csv',name=>'legacy.csv'}) eq 'vault-dx-file-comparison.csv';
die 'Legacy normalized JSON filename was not mapped to the logical download name' unless logical_artifact_name({stored=>'normalized-component-diff.json',name=>'legacy.json'}) eq 'vault-configuration-property-differences.json';
die 'Legacy normalized CSV filename was not mapped to the logical download name' unless logical_artifact_name({stored=>'normalized-component-diff.csv',name=>'legacy.csv'}) eq 'Vault Comparision File - Source and Target.csv';
die 'Legacy review workbook filename was not mapped to the new logical download name' unless logical_artifact_name({stored=>'vault-parity-review-workbook.xlsx',name=>'legacy.xlsx'}) eq 'Compare Source and Target Excel.xlsx';
die 'Single-character activity names should be accepted' unless activity_actor('A') eq 'A';
die 'Blank activity names should be rejected' if defined activity_actor('   ');
my $activity_file="$root/.vault-parity-data/activity/usage.jsonl";
open my $old_activity,'>',$activity_file or die $!;
print $old_activity encode_json({epoch=>time-(8*24*60*60),actor_name=>'Expired user',action=>'launch',password=>'must-not-retain'})."\n";
close $old_activity;
record_usage_activity({actor_name=>'A',action=>'launch'});
open my $activity,'<',$activity_file or die $!; my @activity=map { decode_json($_) } <$activity>; close $activity;
die 'Activity log did not retain the new local usage event' unless @activity == 1 && $activity[0]{actor_name} eq 'A' && $activity[0]{action} eq 'launch';
die 'Activity log retained sensitive fields' if exists $activity[0]{password};
my $no_scope=trend_scope_summary({});
die 'Unscoped comparison was not represented as zero selected components' unless $no_scope->{count} == 0 && $no_scope->{display} eq '0 — None';
my $single_scope=trend_scope_summary({requested_scope=>['objects']});
die 'Single selected component was not represented in trend data' unless $single_scope->{count} == 1 && $single_scope->{display} eq '1 — Objects';
my $all_scope=trend_scope_summary({requested_scope=>[qw(permissions metadata fields layouts widgets objects object_types workflows lifecycles picklists validation_rules tabs reports dashboards security_profiles)]});
die 'All selected components were not represented in trend data' unless $all_scope->{count} == 15 && $all_scope->{all_components} && $all_scope->{display} =~ /^15 — All components: .*Permissions & access.*Security profiles/;

my($source,$target)=("$root/source","$root/target");
make_path("$source/components/Object/account__c","$target/components/Object/account__c");
open my $left,'>',"$source/components/Object/account__c/account__c.mdl" or die $!;
print $left "label('Account')\nactive(true)\nname('account__c')\n";
close $left;
open my $right,'>',"$target/components/Object/account__c/account__c.mdl" or die $!;
print $right "label('Account UAT')\nactive(true)\ndescription('Target only')\n";
close $right;

my $run={id=>'a'x64,source=>'Source',target=>'Target',requested_scope=>['metadata'],artifacts=>[]};
create_normalized_diff($run,$source,$target);
my $records=normalized_records($run);
die 'Expected normalized records' unless @$records == 4;
my %status=map { $_->{property}=>$_->{status} } @$records;
die 'Changed property not detected' unless $status{label} eq 'Changed';
die 'Same property not detected' unless $status{active} eq 'Same';
die 'Missing target property not detected' unless $status{name} eq 'Missing in target';
die 'Added target property not detected' unless $status{description} eq 'Added in target';
die 'Component type not normalized' unless $records->[0]{component_type} eq 'Object';
my $advisories=apply_vault_compare_advisories([
  normalized_record('components/Permissionset/reviewer.mdl','read_permission','Edit','Read','Changed'),
  normalized_record('components/Pagelayout/account.mdl','stage__sys','visible','hidden','Changed')
]);
die 'Permission dependency advisory was not applied' unless $advisories->[0]{validation_note} =~ /effective-access equivalence/ && $advisories->[0]{recommended_action} =~ /Review only/;
die 'Lifecycle-stage page-layout advisory was not applied' unless $advisories->[1]{validation_note} =~ /page-layout exception/ && $advisories->[1]{recommended_action} =~ /stage__sys/;
apply_audit_records($records,[
  {component=>'components/Object/account__c/account__c.mdl',property=>'label',changed_at=>'2026-11-24T10:00:00Z',changed_by=>{user_id=>'source-42',display_name=>'Source Admin',active=>JSON::PP::true()}},
  {component=>'components/Object/account__c/account__c.mdl',changed_at=>'2026-11-23T10:00:00Z',changed_by=>{user_id=>'source-component',display_name=>'Source Component',active=>JSON::PP::true()}}
],[
  {component=>'components/Object/account__c/account__c.mdl',property=>'label',changed_at=>'2026-11-24T11:00:00Z',changed_by=>{user_id=>'target-22',display_name=>'Target Admin',active=>JSON::PP::false()}}
]);
my($audited_label)=grep { $_->{property} eq 'label' } @$records;
my($audited_name)=grep { $_->{property} eq 'name' } @$records;
die 'Source audit timestamp was not matched to normalized key' unless $audited_label->{source_last_modified} eq '2026-11-24T10:00:00Z';
die 'Source audit actor was not matched to normalized key' unless $audited_label->{source_changed_by} eq 'Source Admin' && $audited_label->{source_changed_by_id} eq 'source-42';
die 'Inactive target audit actor was not identified' unless $audited_label->{target_changed_by} eq 'Target Admin (inactive)';
die 'Component-level audit row was not used as a property fallback' unless $audited_name->{source_changed_by} eq 'Source Component';
die 'Unmatched audit data should remain absent' if exists $audited_name->{target_changed_by};
save_normalized_records($run,$records,'Normalized test data');
open my $audit_csv,'<',"$root/.vault-parity-data/reports/$run->{id}/Vault Comparision File - Source and Target.csv" or die $!; my $audit_header=<$audit_csv>; close $audit_csv;
die 'Normalized CSV still exposes deferred audit-attribution columns' if $audit_header =~ /source_changed_by|source_last_modified|target_changed_by|target_last_modified/;
my($difference_report)=grep { $_->{stored} eq 'Vault Comparision File - Source and Target.csv' } @{$run->{artifacts}};
die 'Normalized CSV is not presented as the UI-aligned Difference Report' unless $difference_report->{kind} eq 'Difference Report — matches the UI outcome table';
my $object_only_run={requested_scope=>['objects']};
die 'Object-specific scope did not include objects' unless scope_includes_path($object_only_run,'components/object/account__c/account__c.mdl');
die 'Object-specific scope included an unrelated workflow' if scope_includes_path($object_only_run,'components/workflow/review.mdl');
my %areas=(
  'components/Permissionset/reviewer.mdl'=>'Permission sets & access', 'components/Objectfield/name.mdl'=>'Field-level settings', 'components/Widget/summary.mdl'=>'Widgets', 'components/Pagelayout/account.mdl'=>'Page layouts', 'components/Workflow/review.mdl'=>'Metadata configuration'
);
for my $path(keys %areas){die "Area mapping failed for $path" unless configuration_area($path) eq $areas{$path};}
my %types=(
  'components/Object/account.mdl'=>'Object', 'components/Objecttype/customer.mdl'=>'Object type', 'components/Permissionset/reviewer.mdl'=>'Permission set', 'components/Workflow/review.mdl'=>'Workflow', 'components/Dashboard/home.mdl'=>'Dashboard'
);
for my $path(keys %types){die "Component type mapping failed for $path" unless component_type_for_path($path) eq $types{$path};}
my %native_status_cases=(Same=>'Same','Source only'=>'Missing in target','Target only'=>'Added in target','Modified'=>'Changed');
for my $input(keys %native_status_cases){die "Native status mapping failed for $input" unless native_status($input,'source','target') eq $native_status_cases{$input};}
my $details=normalized_dx_differences($run,'changed','all',0,100,$records);
die 'Changed detail filter did not return the changed property' unless $details->{total} == 1 && $details->{items}[0]{property} eq 'label';
my $complete_details=normalized_dx_differences($run,'complete','all',0,100,$records);
die 'Complete results did not include matching entries' unless $complete_details->{total} == 4 && $complete_details->{summary}{same} == 1;
my $component_details=normalized_dx_differences($run,'all','component:Object',0,100,$records);
die 'Object component-family filter did not return normalized object records' unless $component_details->{total} == 3;
die 'Component-family matching accepted a wrong type' if component_filter_matches($records->[0],'component:Workflow');
my $dashboard=dashboard_data($run);
die 'Dashboard did not summarize normalized differences' unless $dashboard->{total_differences} == 3 && $dashboard->{statuses}{Changed} == 1;
my $downtime=downtime_report();
die 'Downtime report is not explicit about monitoring' unless $downtime->{status} eq 'not_configured' && $downtime->{report_type} eq 'utility_downtime';
my $health=utility_health();
die 'Health report does not expose the UI release version and build' unless $health->{version} eq '0.1.0-local' && defined $health->{build};
open my $watchdog_file,'>',"$root/.vault-parity-data/watchdog-status.json" or die $!;
print $watchdog_file encode_json({status=>'online',checked_at=>'test'});
close $watchdog_file;
$health=utility_health();
die 'Health report does not expose watchdog status' unless $health->{watchdog}{status} eq 'online';

my $baseline_id='b'x64;
make_path("$root/.vault-parity-data/history","$root/.vault-parity-data/reports/$baseline_id");
my $baseline_run={id=>$baseline_id,source=>'Source',target=>'Target',status=>'completed',created_epoch=>time-3600,created_at=>'Baseline',artifacts=>[{stored=>'normalized-component-diff.json'}]};
open my $history,'>',"$root/.vault-parity-data/history/$baseline_id.json" or die $!;
print $history encode_json($baseline_run);
close $history;
my @baseline_records=map { my %copy=%$_; $copy{target_value}='Account' if $copy{property} eq 'label'; $copy{status}='Same' if $copy{property} eq 'label'; \%copy } @$records;
open my $baseline_file,'>',"$root/.vault-parity-data/reports/$baseline_id/normalized-component-diff.json" or die $!;
print $baseline_file encode_json({records=>\@baseline_records});
close $baseline_file;
$run->{created_epoch}=time;
my($recent_records,$recent_context)=recent_change_records($run,$records);
die 'Expected a 24-hour comparison baseline' unless $recent_context->{available};
my($recent_label)=grep { $_->{property} eq 'label' } @$recent_records;
die 'Changed property was not highlighted as updated in 24 hours' unless $recent_label->{changed_in_last_24h} && $recent_label->{recent_change_type} eq 'updated';
my($recent48_records,$recent48_context)=recent_change_records($run,$records,48);
die 'Expected a 48-hour comparison baseline' unless $recent48_context->{available} && $recent48_context->{window_hours} == 48;
my($recent48_label)=grep { $_->{property} eq 'label' } @$recent48_records;
die 'Changed property was not highlighted as updated in 48 hours' unless $recent48_label->{changed_in_last_48h} && $recent48_label->{changed_in_recent_period} && $recent48_label->{recent_period_hours} == 48;

my $xlsx_root="$root/xlsx";
make_path("$xlsx_root/xl/worksheets");
open my $sheet,'>',"$xlsx_root/xl/worksheets/sheet1.xml" or die $!;
print $sheet '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Component</t></is></c><c r="B1" t="inlineStr"><is><t>Property</t></is></c><c r="C1" t="inlineStr"><is><t>Source Value</t></is></c><c r="D1" t="inlineStr"><is><t>Target Value</t></is></c><c r="E1" t="inlineStr"><is><t>Status</t></is></c><c r="F1" t="inlineStr"><is><t>Configuration Area</t></is></c><c r="G1" t="inlineStr"><is><t>Component Type</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>components/Object/account__c/account__c.mdl</t></is></c><c r="B2" t="inlineStr"><is><t>label</t></is></c><c r="C2" t="inlineStr"><is><t>Account</t></is></c><c r="D2" t="inlineStr"><is><t>Account UAT</t></is></c><c r="E2" t="inlineStr"><is><t>Changed</t></is></c><c r="F2" t="inlineStr"><is><t>Metadata configuration</t></is></c><c r="G2" t="inlineStr"><is><t>Object</t></is></c></row></sheetData></worksheet>';
close $sheet;
my $xlsx="$root/native-compare.xlsx";
my $cwd=getcwd; chdir $xlsx_root or die $!;
my $zip_status=system('/usr/bin/zip','-qr',$xlsx,'xl');
chdir $cwd or die $!;
die "Unable to create XLSX fixture (exit $zip_status)" unless $zip_status == 0;
my $workbook_records=native_workbook_records($xlsx);
die 'Expected one native workbook record' unless @$workbook_records == 1;
die 'Workbook status was not normalized' unless $workbook_records->[0]{status} eq 'Changed';
die 'Workbook source value was not read' unless $workbook_records->[0]{source_value} eq 'Account';

print "normalized diff tests passed\n";
