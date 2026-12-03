use strict;
use warnings;
use IO::Socket::INET;
use JSON::PP qw(decode_json encode_json);
use File::Path qw(make_path remove_tree);
use File::Basename qw(basename);
use File::Find qw(find);
use Digest::SHA qw(sha256_hex);
use Time::HiRes qw(time);
use IPC::Open3;
use Symbol qw(gensym);
use Cwd qw(getcwd);
use Encode qw(encode);

my $root = $ENV{VAULT_PARITY_ROOT} || getcwd;
my $data = "$root/.vault-parity-data";
my $retention_seconds = 7 * 24 * 60 * 60;
my $max_retained_runs = 10;
my $api_version = $ENV{VAULT_API_VERSION} || 'v24.3';
my $release_version = '0.1.0-local';
my $build_label = $ENV{VAULT_PARITY_BUILD} || 'local';
my $server_started = int(time);
my $max_requests = int($ENV{VAULT_PARITY_MAX_REQUESTS} || 0);
my $server_port = int($ENV{VAULT_PARITY_PORT} || 8080);
my %sessions;
my %types = (html => 'text/html; charset=utf-8', css => 'text/css; charset=utf-8', js => 'application/javascript; charset=utf-8', json => 'application/json; charset=utf-8', csv => 'text/csv; charset=utf-8', txt => 'text/plain; charset=utf-8', xlsx => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
my $file_comparison_name = 'vault-dx-file-comparison.csv';
my $property_comparison_json_name = 'vault-configuration-property-differences.json';
my $property_comparison_csv_name = 'Vault Comparision File - Source and Target.csv';
my $review_workbook_name = 'Compare Source and Target Excel.xlsx';
make_path("$data/history", "$data/reports", "$data/workspaces", "$data/activity");
$SIG{CHLD} = 'IGNORE';

sub reply { my ($c,$status,$type,$body,$extra)=@_; $extra||=''; print $c "HTTP/1.1 $status\r\nContent-Type: $type\r\nContent-Length: ".length($body)."\r\nCache-Control: no-store, max-age=0\r\nConnection: close\r\n$extra\r\n$body"; }
sub json_reply { reply($_[0],$_[1],'application/json; charset=utf-8',encode_json($_[2])); }
sub read_request {
  my($c)=@_; my $line=<$c>//''; my($method,$path)=$line=~/^(\S+)\s+(\S+)/; my %headers;
  while(my $h=<$c>){last if $h =~ /^\r?\n$/; $h=~s/\r?\n$//; my($k,$v)=split /:\s*/,$h,2; $headers{lc $k}=$v;}
  my $body=''; read($c,$body,$headers{'content-length'}) if $headers{'content-length'}; return($method,$path,$body);
}
sub clean_expired_data {
  for my $dir ("$data/history","$data/reports","$data/workspaces","$data/activity") { opendir my $dh,$dir or next; while(my $e=readdir $dh){next if $e =~ /^\./; my $p="$dir/$e"; next unless -e $p; next if time-(stat($p))[9] <= $retention_seconds; -d $p ? remove_tree($p) : unlink $p;} closedir $dh; }
  # Keep at most the ten newest report runs locally, in addition to the
  # seven-day age limit. Never remove an active collection worker.
  if(opendir my $history,"$data/history"){my @runs=grep{/^[a-f0-9]{64}\.json$/}readdir $history; closedir $history;
    @runs=sort{(stat("$data/history/$b"))[9] <=> (stat("$data/history/$a"))[9]}@runs; my $kept=0;
    for my $entry(@runs){my($id)=$entry =~ /^([a-f0-9]{64})\.json$/; my $run=load_run($id); if($run && $run->{status} eq 'running'){next;} $kept++; next if $kept <= $max_retained_runs; unlink "$data/history/$entry"; remove_tree("$data/reports/$id") if -d "$data/reports/$id"; remove_tree("$data/workspaces/$id") if -d "$data/workspaces/$id";}
  }
  delete $sessions{$_} for grep{$sessions{$_}{expires} <= time} keys %sessions;
}
sub activity_actor { my($value)=@_; $value//=q{}; $value =~ s/^\s+|\s+$//g; return length($value) && length($value) <= 80 && $value !~ /[\x00-\x1F]/ ? $value : undef; }
sub record_usage_activity {
  my($payload)=@_; my $actor=activity_actor($payload->{actor_name}) or return; my %allowed=map{$_=>1}qw(launch connect_source connect_target compare_started manual_run_created artifact_uploaded report_downloaded); my $action=$payload->{action}//q{}; return unless $allowed{$action}; my $file="$data/activity/usage.jsonl"; my $cutoff=time-$retention_seconds; my @retained; if(open my $existing,'<',$file){while(my $line=<$existing>){my $entry=eval{decode_json($line)}; push @retained,$entry if ref($entry) eq 'HASH' && ($entry->{epoch}||0) >= $cutoff;} close $existing;} my $event={at=>scalar gmtime,epoch=>int(time),actor_name=>$actor,action=>$action}; $event->{run_id}=$payload->{run_id} if ($payload->{run_id}//q{}) =~ /^[a-f0-9]{64}$/; push @retained,$event; open my $fh,'>',$file or return; print $fh encode_json($_)."\n" for @retained; close $fh;
}
sub save_run { my($run)=@_; open my $fh,'>',"$data/history/$run->{id}.json" or die 'Unable to save comparison history'; print $fh encode_json($run); close $fh; }
sub load_run { my($id)=@_; return unless $id =~ /^[a-f0-9]{64}$/; open my $fh,'<',"$data/history/$id.json" or return; local $/; my $run=eval{decode_json(<$fh>)}; close $fh; return $run; }
sub saved_environments {
  my $file="$data/saved-environments.json"; open my $fh,'<',$file or return [];
  local $/; my $items=eval{decode_json(<$fh>)}; close $fh;
  return [] unless ref($items) eq 'ARRAY';
  my @safe; for my $item(@$items){next unless ref($item) eq 'HASH' && ($item->{role}//'') =~ /^(?:sit|uat)$/ && ($item->{name}//'') =~ /\S/ && ($item->{url}//'') =~ m{^https://[A-Za-z0-9.-]+(?::\d+)?$} && ($item->{username}//'') =~ /\S/; push @safe,{id=>$item->{id},role=>$item->{role},name=>$item->{name},url=>$item->{url},username=>$item->{username},last_connected_epoch=>$item->{last_connected_epoch},last_connected_at=>$item->{last_connected_at}};}
  return \@safe;
}
sub save_successful_environment {
  my($p)=@_; my $role=$p->{connection_role}//''; return unless $role =~ /^(?:sit|uat)$/;
  my $url=$p->{url}//''; $url =~ s{/$}{}; my $name=$p->{name}//''; my $username=$p->{username}//'';
  return unless $name =~ /\S/ && $username =~ /\S/ && $url =~ m{^https://[A-Za-z0-9.-]+(?::\d+)?$};
  my $id=sha256_hex(join("\x1f",$role,lc($url),lc($username)));
  my $item={id=>$id,role=>$role,name=>$name,url=>$url,username=>$username,last_connected_epoch=>int(time),last_connected_at=>scalar gmtime};
  my @items=grep{($_->{id}//'') ne $id}@{saved_environments()}; unshift @items,$item; splice @items,5 if @items>5;
  open my $fh,'>',"$data/saved-environments.json" or die 'Unable to save successful connection details'; print $fh encode_json(\@items); close $fh;
  return \@items;
}
sub add_event { my($id,$message)=@_; my $run=load_run($id) or return; push @{$run->{events}}, {at=>scalar gmtime,message=>$message}; save_run($run); }
sub write_worker_phase { my($file,$message)=@_; open my $fh,'>',$file or return; print $fh $message; close $fh; }
sub worker_phase { my($run)=@_; return undef unless $run->{status} eq 'running'; my $file="$data/workspaces/$run->{id}/phase"; open my $fh,'<',$file or return 'Vault DX worker is initializing.'; my $phase=<$fh>//''; close $fh; $phase =~ s/[\r\n]+$//; return length $phase ? $phase : 'Vault DX worker is initializing.'; }
sub collect_worker_phase_events {
  my($run)=@_; return unless $run->{status} eq 'running'; my $file="$data/workspaces/$run->{id}/phase-events"; open my $fh,'<',$file or return; my @lines=<$fh>; close $fh; my $seen=$run->{phase_event_count}||0; return if $seen >= @lines;
  for my $line(@lines[$seen..$#lines]){chomp $line; my($at,$message)=split /\t/,$line,2; next unless defined $message && length $message; push @{$run->{events}}, {at=>$at,message=>$message};}
  $run->{phase_event_count}=scalar @lines; save_run($run);
}
sub form_encode { my($value)=@_; $value=encode('UTF-8',$value // ''); $value =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X',ord($1))/ge; return $value; }
sub url_decode { my($value)=@_; $value//=q{}; $value =~ tr/+/ /; $value =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg; return $value; }
sub vault_auth {
  my($p)=@_; my $base=$p->{url}//''; $base =~ s{/$}{};
  die 'Vault URL must use HTTPS.' unless $base =~ m{^https://[A-Za-z0-9.-]+(?::\d+)?$};
  die 'Enter username before testing.' unless length($p->{username}//''); die 'Enter credential before testing.' unless length($p->{password}//'');
  my $err=gensym; my $pid=open3(my $in,my $out,$err,'curl','--silent','--show-error','--request','POST','--header','Content-Type: application/x-www-form-urlencoded','--data-binary','@-','--connect-timeout','10','--max-time','25','--write-out','\n%{http_code}',"$base/api/$api_version/auth");
  print $in 'username='.form_encode($p->{username}).'&password='.form_encode($p->{password}); close $in;
  local $/; my $raw=<$out>//''; <$err>; waitpid($pid,0); my($content,$status)=$raw =~ /\A(.*)\n(\d{3})\z/s;
  die 'Could not reach the Vault URL. Check network access, IP allow-list, proxy, and TLS requirements.' unless defined $status;
  die 'Could not reach the Vault URL. Check network access, IP allow-list, proxy, DNS, and TLS requirements.' if $status == 0;
  die "Vault authentication failed (HTTP $status). Confirm the credential type and Vault API access." unless $status==200;
  my $result=eval{decode_json($content)}||{}; my $session=$result->{sessionId}//$result->{data}{sessionId}; die 'Vault did not return a session ID. Confirm the User ID/password and Vault API access.' unless $session;
  my $id=sha256_hex(join(':',$base,$p->{username},time,rand)); $sessions{$id}={url=>$base,username=>$p->{username},session=>$session,expires=>time+1800}; return $id;
}
sub dx_command {
  my $local_bin="$root/.tools/vault-dx/vault";
  my $bin=$ENV{VAULT_DX_BIN} || (-x $local_bin ? $local_bin : 'vault');
  if($bin =~ m{/}) { return(-x $bin ? JSON::PP::true : JSON::PP::false, -x $bin ? $bin : undef); }
  for my $dir (split /:/, $ENV{PATH} || '') { my $path="$dir/$bin"; return(JSON::PP::true,$path) if -x $path; }
  return(JSON::PP::false,undef);
}
sub dx_runner { my $runner=$ENV{VAULT_DX_RUNNER} || "$root/dx-runner.sh"; return -x $runner ? $runner : undef; }
sub csv_value { my($v)=@_; $v //=''; $v =~ s/"/""/g; return '"'.$v.'"'; }
sub workspace_files {
  my($root)=@_; my %files;
  find({no_chdir=>1,wanted=>sub { return if -d $_; my $path=$File::Find::name; (my $relative=$path)=~s/^\Q$root\E\/?//; $files{$relative}=$path if length $relative; }},$root);
  return \%files;
}
sub file_digest { my($path)=@_; open my $fh,'<',$path or die 'Unable to read DX export'; binmode $fh; local $/; my $content=<$fh>; close $fh; return sha256_hex($content); }
sub artifact_for { my($run,@names)=@_; my %wanted=map{$_=>1}@names; return (grep{$wanted{$_->{stored}//q{}}}@{$run->{artifacts}||[]})[0]; }
sub logical_artifact_name { my($artifact)=@_; my $stored=$artifact->{stored}//q{}; return $file_comparison_name if $stored eq 'dx-file-diff.csv'; return $property_comparison_json_name if $stored eq 'normalized-component-diff.json'; return $property_comparison_csv_name if $stored eq 'normalized-component-diff.csv' || $stored eq 'vault-configuration-property-differences.csv'; return $review_workbook_name if $stored eq 'vault-parity-review-workbook.xlsx'; return $artifact->{name}||$stored; }
sub public_artifacts { my($run)=@_; return [map{my %copy=%$_; $copy{name}=logical_artifact_name($_); $copy{kind}='Excel comparison dashboard: clickable status details, filters, raw data, and component-family tabs' if ($copy{stored}//q{}) eq $review_workbook_name || ($copy{stored}//q{}) eq 'vault-parity-review-workbook.xlsx'; my $file="$data/reports/$run->{id}/$copy{stored}"; if(-f $file){$copy{bytes}=-s $file; $copy{generated_at}||=scalar gmtime((stat($file))[9]);} $copy{download_count}||=0; \%copy}@{$run->{artifacts}||[]}]; }
sub create_dx_diff {
  my($run,$source_dir,$target_dir)=@_; my $source=workspace_files($source_dir); my $target=workspace_files($target_dir); my %all=map{$_=>1}(keys %$source,keys %$target); my @rows; my %counts=(added=>0,removed=>0,changed=>0,same=>0);
  for my $path(sort {lc($a) cmp lc($b) || $a cmp $b} keys %all){next unless scope_includes_path($run,$path); my $status; if(!exists $source->{$path}){$status='Added in target';$counts{added}++}elsif(!exists $target->{$path}){$status='Missing in target';$counts{removed}++}elsif(file_digest($source->{$path}) ne file_digest($target->{$path})){$status='Changed';$counts{changed}++}else{$status='Same';$counts{same}++} push @rows,[$status,$path];}
  my $folder="$data/reports/$run->{id}"; make_path($folder); my $stored=$file_comparison_name; open my $fh,'>',"$folder/$stored" or die 'Unable to write DX diff'; print $fh "status,path\n"; print $fh join(',',map{csv_value($_)}@$_)."\n" for @rows; close $fh;
  my $bytes=-s "$folder/$stored"; push @{$run->{artifacts}},{name=>$file_comparison_name,stored=>$stored,bytes=>$bytes,kind=>'Vault DX file-level comparison'};
  $run->{summary}=\%counts;
}
sub configuration_area {
  my($path)=@_; my $value=lc($path // '');
  return 'Permission sets & access' if $value =~ m{(?:^|/)(?:permissionset|rolepermissionset|securityprofile|atomicsecurity)(?:/|\.|$)} || $value =~ /permission/;
  return 'Field-level settings' if $value =~ m{(?:^|/)(?:docfield|objectfield|fieldsecurity|searchablefield)(?:/|\.|$)} || $value =~ /field/ && $value !~ /layout/;
  return 'Widgets' if $value =~ /widget/;
  return 'Page layouts' if $value =~ m{(?:^|/)(?:pagelayout|listlayout|docfieldlayout|layout|layoutrule|layoutprofile)(?:/|\.|$)} || $value =~ /page.*layout/;
  return 'Metadata configuration' if $value =~ m{^\.vault/(?:metadata|relationships)\.json$} || $value =~ m{^components/(?:object|objecttype|picklist|lifecycle|workflow|validation|tab|page|report|dashboard)/} || $value =~ m{^\.vault/metadata/};
  return 'Other configuration';
}
sub scope_includes_path {
  my($run,$path)=@_; my %selected=map{$_=>1}@{$run->{requested_scope}||[]}; return 1 unless %selected;
  my $area=configuration_area($path); return 1 if $selected{permissions} && $area eq 'Permission sets & access'; return 1 if $selected{fields} && $area eq 'Field-level settings'; return 1 if $selected{layouts} && $area eq 'Page layouts'; return 1 if $selected{widgets} && $area eq 'Widgets'; return 1 if $selected{metadata} && ($area eq 'Metadata configuration' || $area eq 'Other configuration');
  my $value=lc($path||q{}); my %component_patterns=(objects=>qr{^components/object/},object_types=>qr{^components/objecttype/},workflows=>qr{^components/workflow/},lifecycles=>qr{^components/lifecycle/},picklists=>qr{^components/picklist/},validation_rules=>qr{^components/validation/},tabs=>qr{^components/tab/},reports=>qr{^components/report/},dashboards=>qr{^components/dashboard/},security_profiles=>qr{^components/(?:securityprofile|atomicsecurity)/});
  return 1 if grep{$selected{$_} && $value =~ $component_patterns{$_}}keys %component_patterns; return 0;
}
sub component_type_for_path {
  my($path)=@_; my($type)=$path =~ m{^components/([^/]+)/}; $type||='Vault metadata';
  my %names=(object=>'Object',objecttype=>'Object type',objectfield=>'Object field',docfield=>'Document field',permissionset=>'Permission set',rolepermissionset=>'Role permission set',securityprofile=>'Security profile',atomicsecurity=>'Atomic security',workflow=>'Workflow',lifecycle=>'Lifecycle',picklist=>'Picklist',pagelayout=>'Page layout',layout=>'Page layout',widget=>'Widget',validation=>'Validation rule',tab=>'Tab',report=>'Report',dashboard=>'Dashboard');
  return $names{lc $type} || $type;
}
sub canonical_value { my($value)=@_; $value//=q{}; $value =~ s/\r//g; $value =~ s/^\s+|\s+$//g; $value =~ s/\s+/ /g; return substr($value,0,4000); }
sub add_property { my($properties,$key,$value)=@_; $key=canonical_value($key); $value=canonical_value($value); return unless length $key; my $base=$key; my $number=2; $key="$base #".$number++ while exists $properties->{$key}; $properties->{$key}=$value; }
sub mdl_properties {
  my($path)=@_; open my $fh,'<',$path or return {}; binmode $fh; local $/; my $content=<$fh>//q{}; close $fh; my %properties; my $line_no=0;
  for my $line(split /\n/,$content){$line_no++; $line =~ s/\r$//; $line =~ s/^\s+|\s+$//g; next unless length $line; next if $line =~ m{^(?://|#)};
    if($line =~ /^([A-Za-z_][\w.-]*)\s*\((.*)\)\s*[,;]?$/){add_property(\%properties,$1,$2); next;}
    if($line =~ /^([A-Za-z_][\w.-]*)\s*[:=]\s*(.+?)\s*[,;]?$/){add_property(\%properties,$1,$2); next;}
    next if $line =~ /^[{}(),;]+$/;
    add_property(\%properties,"statement $line_no",$line);
  }
  $properties{'__component__'}='present' unless %properties; return \%properties;
}
sub recommended_action { my($status,$source,$target)=@_; return 'Align the target value with the source value after review.' if $status eq 'Changed'; return 'Create or deploy this source entry in the target, or approve it as intentionally excluded.' if $status eq 'Missing in target'; return 'Create this entry in the source, remove it from the target, or approve it as intentionally target-only.' if $status eq 'Added in target'; return 'No action required.'; }
sub normalized_record { my($path,$property,$source,$target,$status)=@_; return {configuration_area=>configuration_area($path),component_type=>component_type_for_path($path),component=>$path,property=>$property,source_value=>defined $source ? $source : q{},target_value=>defined $target ? $target : q{},status=>$status,recommended_action=>recommended_action($status,$source,$target)}; }
sub apply_vault_compare_advisories {
  my($records)=@_;
  for my $record(@$records){
    next if ($record->{status}||q{}) eq 'Same'; my $path=lc($record->{component}||q{}); my $property=lc($record->{property}||q{}); my $values=lc(join ' ',map{$record->{$_}||q{}}qw(source_value target_value));
    if(($record->{configuration_area}||q{}) eq 'Permission sets & access' && (($property =~ /(?:^|[_\s])read(?:$|[_\s])/ && $values =~ /edit/) || ($property =~ /participate/ && $values =~ /esignature/))){
      $record->{validation_note}='Potential effective-access equivalence: a controlling permission may imply this dependent permission. Validate with the approved permission-dependency catalogue before remediation.';
      $record->{recommended_action}='Review only: potential permission dependency may provide equivalent effective access; confirm before aligning configuration.';
    }
    if((($record->{configuration_area}||q{}) eq 'Page layouts' || $path =~ /layout/) && ($property =~ /(?:stage__sys|state_stage_id__sys)/ || $values =~ /(?:stage__sys|state_stage_id__sys)/)){
      $record->{validation_note}='Known Vault Compare page-layout exception: Lifecycle Stage or Lifecycle State Stage ID can appear as a difference when visible on an object layout.';
      $record->{recommended_action}='Review the page layout: remove Lifecycle Stage (stage__sys) or Lifecycle State Stage ID (state_stage_id__sys) if this documented Vault Compare exception is not needed.';
    }
  }
  return $records;
}
sub audit_value { my($row,@names)=@_; return q{} unless ref($row) eq 'HASH'; for my $name(@names){return $row->{$name} if exists $row->{$name} && defined $row->{$name};} return q{}; }
sub audit_component_key { my($component,$property)=@_; $component=lc canonical_value($component); $component =~ s{\\}{/}g; $component =~ s{^/+}{}; $property=lc canonical_value(defined $property && length $property ? $property : '__component__'); return join "\x1f",$component,$property; }
sub audit_actor {
  my($actor,$row)=@_; my($id,$display,$active);
  if(ref($actor) eq 'HASH'){ $id=canonical_value(audit_value($actor,qw(user_id id username user_name))); $display=canonical_value(audit_value($actor,qw(display_name name username user_name))); $active=audit_value($actor,qw(active is_active status)); }
  else { $display=canonical_value($actor); }
  $id ||= canonical_value(audit_value($row,qw(changed_by_id user_id actor_id))); $display ||= canonical_value(audit_value($row,qw(changed_by_display changed_by_name user_name username))); $active=audit_value($row,qw(user_active active is_active)) unless defined $active && length $active;
  $display ||= $id || 'Unknown audit user';
  # The stable Vault user ID remains available for matching renamed accounts, while
  # display names can be pseudonymised when the utility is operated in a restricted view.
  $display='Audit user '.substr(sha256_hex($id || $display),0,12) if $ENV{VAULT_PARITY_AUDIT_REDACT_IDENTITIES};
  my $inactive=defined($active) && length($active) && ($active =~ /^(?:0|false|inactive|disabled)$/i);
  $display.=' (inactive)' if $inactive && $display !~ /\(inactive\)$/;
  return ($display,$id,$inactive);
}
sub normalize_audit_record {
  my($row,$side,$sequence)=@_; return unless ref($row) eq 'HASH';
  my $component=canonical_value(audit_value($row,qw(component component_path path entry component_name)));
  return unless length $component;
  my $property=canonical_value(audit_value($row,qw(property property_name attribute setting field))) || '__component__';
  my $changed_at=canonical_value(audit_value($row,qw(changed_at last_modified modified_at timestamp date)));
  my($changed_by,$changed_by_id,$inactive)=audit_actor($row->{changed_by},$row);
  return {key=>audit_component_key($component,$property),component=>$component,property=>$property,changed_at=>$changed_at,changed_by=>$changed_by,changed_by_id=>$changed_by_id,inactive=>$inactive,sequence=>$sequence||0,side=>$side};
}
sub audit_index {
  my($rows,$side)=@_; my %index; return \%index unless ref($rows) eq 'ARRAY'; my $sequence=0;
  for my $row(@$rows){my $audit=normalize_audit_record($row,$side,++$sequence) || next; my $old=$index{$audit->{key}}; next if $old && (($audit->{changed_at}||q{}) cmp ($old->{changed_at}||q{})) < 0; $index{$audit->{key}}=$audit;}
  return \%index;
}
sub apply_audit_records {
  my($records,$source_rows,$target_rows)=@_; my $source_index=audit_index($source_rows,'source'); my $target_index=audit_index($target_rows,'target');
  for my $record(@$records){
    my $exact=audit_component_key($record->{component},$record->{property}); my $component_only=audit_component_key($record->{component},'__component__');
    my $source=$source_index->{$exact} || $source_index->{$component_only}; my $target=$target_index->{$exact} || $target_index->{$component_only};
    if($source){$record->{source_last_modified}=$source->{changed_at} if length $source->{changed_at}; $record->{source_changed_by}=$source->{changed_by} if length $source->{changed_by}; $record->{source_changed_by_id}=$source->{changed_by_id} if length $source->{changed_by_id};}
    if($target){$record->{target_last_modified}=$target->{changed_at} if length $target->{changed_at}; $record->{target_changed_by}=$target->{changed_by} if length $target->{changed_by}; $record->{target_changed_by_id}=$target->{changed_by_id} if length $target->{changed_by_id};}
  }
  return $records;
}
sub normalized_summary { my($records)=@_; my %counts=(added=>0,removed=>0,changed=>0,same=>0); for my $record(@$records){$counts{added}++ if $record->{status} eq 'Added in target'; $counts{removed}++ if $record->{status} eq 'Missing in target'; $counts{changed}++ if $record->{status} eq 'Changed'; $counts{same}++ if $record->{status} eq 'Same';} return \%counts; }
sub save_normalized_records {
  my($run,$records,$kind)=@_; apply_vault_compare_advisories($records); my $folder="$data/reports/$run->{id}"; make_path($folder); my $json_name=$property_comparison_json_name; open my $json,'>',"$folder/$json_name" or die 'Unable to write normalized comparison'; print $json encode_json({version=>1,source=>$run->{source},target=>$run->{target},records=>$records}); close $json;
  my $csv_name=$property_comparison_csv_name; open my $csv,'>',"$folder/$csv_name" or die 'Unable to write normalized comparison CSV'; print $csv "configuration_area,component_type,component,property,source_value,target_value,status,recommended_action\n"; print $csv join(',',map{csv_value($_)}@{$_}{qw(configuration_area component_type component property source_value target_value status recommended_action)})."\n" for @$records; close $csv;
  @{$run->{artifacts}}=grep{$_->{stored} ne $json_name && $_->{stored} ne $csv_name && $_->{stored} ne 'normalized-component-diff.json' && $_->{stored} ne 'normalized-component-diff.csv' && $_->{stored} ne 'vault-configuration-property-differences.csv'}@{$run->{artifacts}||[]}; push @{$run->{artifacts}},{name=>$json_name,stored=>$json_name,bytes=>-s "$folder/$json_name",kind=>$kind||'Normalized component and property diff'},{name=>$csv_name,stored=>$csv_name,bytes=>-s "$folder/$csv_name",kind=>'Difference Report — matches the UI outcome table'}; $run->{summary}=normalized_summary($records);
}
sub create_review_workbook {
  my($run)=@_; my $source=artifact_for($run,$property_comparison_csv_name,'normalized-component-diff.csv','vault-configuration-property-differences.csv') or return 'Normalized comparison CSV is unavailable.';
  my $input="$data/reports/$run->{id}/$source->{stored}"; my $output="$data/reports/$run->{id}/$review_workbook_name"; my $tool="$root/tools/create_comparison_workbook.pl";
  return 'Workbook generator is unavailable.' unless -f $tool && -f $input;
  my $exit=system($^X,$tool,$input,$output,$run->{source}//'Source',$run->{target}//'Target',encode_json($run->{summary}||{}));
  return 'Workbook generator did not complete successfully.' unless $exit==0 && -s $output;
  @{$run->{artifacts}}=grep{$_->{stored} ne $review_workbook_name && $_->{stored} ne 'vault-parity-review-workbook.xlsx'}@{$run->{artifacts}||[]}; push @{$run->{artifacts}},{name=>$review_workbook_name,stored=>$review_workbook_name,bytes=>-s $output,kind=>'Excel comparison dashboard: clickable status details, filters, raw data, and component-family tabs'};
  return;
}
sub create_normalized_diff {
  my($run,$source_dir,$target_dir)=@_; my $source=workspace_files($source_dir); my $target=workspace_files($target_dir); my %all=map{$_=>1}(keys %$source,keys %$target); my @records; my %counts=(added=>0,removed=>0,changed=>0,same=>0);
  for my $path(sort {lc($a) cmp lc($b) || $a cmp $b} keys %all){next unless scope_includes_path($run,$path); my $left=exists $source->{$path} ? mdl_properties($source->{$path}) : {}; my $right=exists $target->{$path} ? mdl_properties($target->{$path}) : {}; my %properties=map{$_=>1}(keys %$left,keys %$right);
    for my $property(sort {lc($a) cmp lc($b) || $a cmp $b} keys %properties){my($source_value,$target_value)=($left->{$property},$right->{$property}); my $status=!exists $left->{$property} ? 'Added in target' : !exists $right->{$property} ? 'Missing in target' : $source_value eq $target_value ? 'Same' : 'Changed'; $counts{added}++ if $status eq 'Added in target'; $counts{removed}++ if $status eq 'Missing in target'; $counts{changed}++ if $status eq 'Changed'; $counts{same}++ if $status eq 'Same'; push @records,normalized_record($path,$property,$source_value,$target_value,$status);}
  }
  save_normalized_records($run,\@records,'Normalized MDL component and property diff');
}
sub normalized_records {
  my($run)=@_; my $artifact=artifact_for($run,$property_comparison_json_name,'normalized-component-diff.json'); return unless $artifact;
  my $file="$data/reports/$run->{id}/$artifact->{stored}";
  # A full JSON decode of a very large DX collection blocks this single-process
  # utility. The file-level index remains fast and still supports all filters.
  return if !-f $file || (-s $file) > 16*1024*1024;
  open my $fh,'<',$file or return; local $/; my $document=eval{decode_json(<$fh>)}; close $fh; return $document && ref($document->{records}) eq 'ARRAY' ? $document->{records} : undef;
}
sub component_filter_matches { my($record,$selection)=@_; return 1 if $selection eq 'all'; return ($record->{configuration_area}||'Other configuration') eq $selection unless $selection =~ /^component:(.+)$/; return ($record->{component_type}||'') eq $1; }
sub run_epoch { my($run)=@_; return $run->{created_epoch} || $run->{started_epoch} || 0; }
sub normalized_record_key { my($record)=@_; return join "\x1f", map {lc canonical_value($_)} ($record->{component},$record->{property}); }
sub normalized_record_signature { my($record)=@_; return join "\x1f", map {canonical_value($_)} ($record->{status},$record->{source_value},$record->{target_value}); }
sub recent_change_records {
  my($run,$records,$hours)=@_; $hours//=24; my $run_time=run_epoch($run); return ($records,{available=>JSON::PP::false,reason=>'The comparison timestamp is unavailable.'}) unless $run_time;
  opendir my $dh,"$data/history" or return ($records,{available=>JSON::PP::false,reason=>'Retained comparison history is unavailable.'});
  my @candidates=grep{$_ && $_->{id} ne $run->{id} && $_->{status} eq 'completed' && lc($_->{source}||q{}) eq lc($run->{source}||q{}) && lc($_->{target}||q{}) eq lc($run->{target}||q{}) && run_epoch($_) < $run_time && run_epoch($_) >= $run_time-$hours*60*60} map{load_run($_ =~ s/\.json$//r)}grep{/^[a-f0-9]{64}\.json$/}readdir $dh; closedir $dh;
  @candidates=sort{run_epoch($b)<=>run_epoch($a)}@candidates; my $baseline=$candidates[0]; return ($records,{available=>JSON::PP::false,reason=>"No earlier completed comparison for this environment pair was retained within the last $hours hours."}) unless $baseline;
  my $baseline_records=normalized_records($baseline); return ($records,{available=>JSON::PP::false,reason=>'The earlier comparison does not have normalized component records.'}) unless $baseline_records;
  my %previous=map{normalized_record_key($_)=>$_}@$baseline_records; my @annotated;
  my $flag="changed_in_last_${hours}h"; for my $record(@$records){my %copy=%$record; my $prior=$previous{normalized_record_key($record)}; if(!$prior){$copy{$flag}=JSON::PP::true; $copy{changed_in_recent_period}=JSON::PP::true; $copy{recent_period_hours}=$hours; $copy{recent_change_type}=$record->{status} eq 'Same' ? 'newly recorded' : 'introduced';} elsif(normalized_record_signature($prior) ne normalized_record_signature($record)){$copy{$flag}=JSON::PP::true; $copy{changed_in_recent_period}=JSON::PP::true; $copy{recent_period_hours}=$hours; $copy{recent_change_type}=$record->{status} eq 'Same' ? 'resolved' : 'updated';} push @annotated,\%copy;}
  return (\@annotated,{available=>JSON::PP::true,baseline_run_id=>$baseline->{id},baseline_created_at=>$baseline->{created_at},baseline_age_seconds=>$run_time-run_epoch($baseline),window_hours=>$hours});
}
sub unzip_content { my($file,$entry)=@_; open my $fh,'-|','unzip','-p',$file,$entry or return; local $/; my $content=<$fh>; close $fh; return $content; }
sub unzip_entries { my($file)=@_; open my $fh,'-|','unzip','-Z1',$file or return (); my @entries=<$fh>; close $fh; chomp @entries; return @entries; }
sub xml_unescape { my($value)=@_; $value//=q{}; $value =~ s/<[^>]+>//g; $value =~ s/&amp;/&/g; $value =~ s/&lt;/</g; $value =~ s/&gt;/>/g; $value =~ s/&quot;/"/g; $value =~ s/&apos;/'/g; return canonical_value($value); }
sub xlsx_column { my($reference)=@_; my($letters)=($reference||q{}) =~ /^([A-Z]+)/; return 0 unless $letters; my $column=0; $column=$column*26+ord($_)-64 for split //,$letters; return $column; }
sub native_status { my($value,$source,$target)=@_; my $status=lc canonical_value($value); return 'Same' if $status =~ /same|identical|match|equal/; return 'Missing in target' if $status =~ /missing.*target|source.?only|not.*target/; return 'Added in target' if $status =~ /added.*target|target.?only|not.*source/; return 'Changed' if $status =~ /change|different|mismatch|modified|update/; return 'Added in target' if !length($source//q{}) && length($target//q{}); return 'Missing in target' if length($source//q{}) && !length($target//q{}); return 'Changed' if canonical_value($source) ne canonical_value($target); return 'Same'; }
sub native_workbook_records {
  my($file)=@_; my @all_entries=unzip_entries($file); my @entries=grep{m{^xl/worksheets/sheet\d+\.xml$}}@all_entries; return [] unless @entries; my $shared=(grep{$_ eq 'xl/sharedStrings.xml'}@all_entries) ? (unzip_content($file,'xl/sharedStrings.xml')||q{}) : q{}; my @strings=map{xml_unescape($_)}$shared =~ m{<si\b[^>]*>(.*?)</si>}sg; my @records;
  for my $entry(@entries){my $xml=unzip_content($file,$entry)||next; my @rows; while($xml =~ m{<row\b[^>]*>(.*?)</row>}sg){my %row; my $body=$1; while($body =~ m{<c\b([^>]*)>(.*?)</c>}sg){my($attributes,$cell)=($1,$2); my($reference)=$attributes =~ /\br="([A-Z]+\d+)"/; next unless $reference; my($type)=$attributes =~ /\bt="([^"]+)"/; my($raw)=$cell =~ m{<v>(.*?)</v>}s; $raw=$1 if !defined $raw && $cell =~ m{<t[^>]*>(.*?)</t>}s; my $value=defined $raw ? ($type&&$type eq 's' ? ($strings[$raw]//q{}) : xml_unescape($raw)) : q{}; $row{xlsx_column($reference)}=$value;} push @rows,\%row if %row;}
    next unless @rows; my %headers=map{$_=>lc($rows[0]{$_}//q{})}keys %{$rows[0]}; my %column; for my $column_number(keys %headers){my $header=$headers{$column_number}; $column{status}//=$column_number if $header =~ /status|result|comparison/; $column{component}//=$column_number if $header =~ /component|object|entry|path|name/; $column{property}//=$column_number if $header =~ /property|attribute|setting|field/; $column{source_modified}//=$column_number if $header =~ /source.*(?:last.*modified|modified.*date|changed)/; $column{target_modified}//=$column_number if $header =~ /target.*(?:last.*modified|modified.*date|changed)/; $column{source_changed_by}//=$column_number if $header =~ /source.*(?:changed by|modified by|last modified by|user)/; $column{target_changed_by}//=$column_number if $header =~ /target.*(?:changed by|modified by|last modified by|user)/; $column{source}//=$column_number if $header =~ /source.*value|source environment|source vault|^source$/; $column{target}//=$column_number if $header =~ /target.*value|target environment|target vault|^target$/; $column{area}//=$column_number if $header =~ /configuration area|category|area/; $column{type}//=$column_number if $header =~ /component type|object type|^type$/; }
    next unless ($column{component} || $column{status}) && @rows > 1; for my $row(@rows[1..$#rows]){my $component=canonical_value($row->{$column{component}}//q{}); next unless length $component; my $property=canonical_value($row->{$column{property}}//q{}) || '__component__'; my $source=canonical_value($row->{$column{source}}//q{}); my $target=canonical_value($row->{$column{target}}//q{}); my $status=native_status($row->{$column{status}},$source,$target); my $record=normalized_record($component,$property,$source,$target,$status); $record->{source_last_modified}=canonical_value($row->{$column{source_modified}}) if $column{source_modified} && length canonical_value($row->{$column{source_modified}}); $record->{target_last_modified}=canonical_value($row->{$column{target_modified}}) if $column{target_modified} && length canonical_value($row->{$column{target_modified}}); $record->{source_changed_by}=canonical_value($row->{$column{source_changed_by}}) if $column{source_changed_by} && length canonical_value($row->{$column{source_changed_by}}); $record->{target_changed_by}=canonical_value($row->{$column{target_changed_by}}) if $column{target_changed_by} && length canonical_value($row->{$column{target_changed_by}}); $record->{configuration_area}=canonical_value($row->{$column{area}}) if $column{area} && length canonical_value($row->{$column{area}}); $record->{component_type}=canonical_value($row->{$column{type}}) if $column{type} && length canonical_value($row->{$column{type}}); push @records,$record; }
  }
  return \@records;
}
sub normalized_dx_differences {
  my($run,$filter,$area,$offset,$limit,$records,$search)=@_; my %wanted=(all=>undef,complete=>undef,changed=>'Changed',missing=>'Missing in target',added=>'Added in target',same=>'Same'); my %summary_key=('Changed'=>'changed','Missing in target'=>'removed','Added in target'=>'added','Same'=>'same'); my %areas; my %summary=(changed=>0,removed=>0,added=>0,same=>0); my $recent_context; my $needle=lc canonical_value($search);
  my $recent_hours=$filter eq 'recent48' ? 48 : 24; ($records,$recent_context)=recent_change_records($run,$records,$recent_hours) if $filter =~ /^recent(?:48)?$/; my $recent_flag="changed_in_last_${recent_hours}h"; my @matching=grep{$filter =~ /^recent(?:48)?$/ ? $_->{$recent_flag} : ($filter eq 'complete' ? 1 : ($filter eq 'all' ? $_->{status} ne 'Same' : $_->{status} eq $wanted{$filter}))}@$records; for my $record(@matching){$areas{$record->{configuration_area}||'Other configuration'}++; $summary{$summary_key{$record->{status}}}++ if component_filter_matches($record,$area);} if($filter eq 'all'){for my $record(@$records){next unless $record->{status} eq 'Same'; $summary{same}++ if component_filter_matches($record,$area);}} @matching=grep{my $record=$_; component_filter_matches($record,$area) && (!$needle || index(lc(join(' ',map{$record->{$_}//q{}}qw(configuration_area component_type component property source_value target_value))),$needle)>=0)}@matching; @matching=sort{lc($a->{component_type}||$a->{configuration_area}||q{}) cmp lc($b->{component_type}||$b->{configuration_area}||q{}) || lc($a->{component}) cmp lc($b->{component}) || lc($a->{property}) cmp lc($b->{property})}@matching; my $total=@matching; my $last=$offset+$limit-1; my @items=$offset<$total ? @matching[$offset..($last<$total?$last:$total-1)] : (); return {items=>\@items,total=>$total,offset=>$offset,limit=>$limit,filter=>$filter,configuration_area=>$area,search=>$search||q{},areas=>\%areas,summary=>\%summary,recent_change_context=>$recent_context};
}
sub dx_differences {
  my($run,$filter,$area,$offset,$limit,$search)=@_; my $records=normalized_records($run); return normalized_dx_differences($run,$filter,$area,$offset,$limit,$records,$search) if $records; my $artifact=artifact_for($run,$file_comparison_name,'dx-file-diff.csv'); return unless $artifact;
  my $file="$data/reports/$run->{id}/$artifact->{stored}"; open my $fh,'<',$file or return; <$fh>;
  my %wanted=(all=>undef,complete=>undef,changed=>'Changed',missing=>'Missing in target',added=>'Added in target',same=>'Same'); my %summary_key=('Changed'=>'changed','Missing in target'=>'removed','Added in target'=>'added','Same'=>'same'); my @matching; my %areas; my %filtered_summary=(changed=>0,removed=>0,added=>0,same=>0); my $needle=lc canonical_value($search);
  while(my $line=<$fh>){$line =~ s/[\r\n]+$//; next unless $line =~ /^"((?:""|[^"])*)","((?:""|[^"])*)"$/; my($status,$path)=($1,$2); $status =~ s/""/"/g; $path =~ s/""/"/g; next if $filter eq 'all' ? $status eq 'Same' : ($filter eq 'complete' ? 0 : $status ne $wanted{$filter}); next if $needle && index(lc($path),$needle)<0; push @matching,{status=>$status,path=>$path,configuration_area=>configuration_area($path),component_type=>component_type_for_path($path)};}
  close $fh; for my $item(@matching){$areas{$item->{configuration_area}}++; $filtered_summary{$summary_key{$item->{status}}}++ if component_filter_matches($item,$area);} if($filter eq 'all'){open my $same_fh,'<',$file or return; <$same_fh>; while(my $line=<$same_fh>){$line =~ s/[\r\n]+$//; next unless $line =~ /^"((?:""|[^"])*)","((?:""|[^"])*)"$/; my($status,$path)=($1,$2); next unless $status eq 'Same'; $path =~ s/""/"/g; my $item={configuration_area=>configuration_area($path),component_type=>component_type_for_path($path)}; $filtered_summary{same}++ if component_filter_matches($item,$area);} close $same_fh;} @matching=grep{component_filter_matches($_,$area)}@matching; @matching=sort {lc($a->{component_type}||$a->{configuration_area}) cmp lc($b->{component_type}||$b->{configuration_area}) || lc($a->{path}) cmp lc($b->{path}) || $a->{path} cmp $b->{path}} @matching; my $total=@matching; my $last=$offset+$limit-1; my @items=$offset < $total ? @matching[$offset..($last < $total ? $last : $total-1)] : (); return {items=>\@items,total=>$total,offset=>$offset,limit=>$limit,filter=>$filter,configuration_area=>$area,areas=>\%areas,summary=>\%filtered_summary};
}
sub dashboard_data {
  my($run)=@_; my $records=normalized_records($run); if($records){my(%areas,%statuses); my @top; my($total,$risk)=(0,0); my %weights=('Permission sets & access'=>5,'Field-level settings'=>4,'Widgets'=>3,'Page layouts'=>3,'Metadata configuration'=>2,'Other configuration'=>1); for my $record(@$records){next if $record->{status} eq 'Same'; my $area=$record->{configuration_area}||'Other configuration'; $areas{$area}++; $statuses{$record->{status}}++; $total++; my $severity=$weights{$area}||1; $severity++ if $record->{status} eq 'Missing in target'; $risk+=$severity; push @top,{path=>"$record->{component} · $record->{property}",status=>$record->{status},configuration_area=>$area,severity=>$severity};} @top=sort{$b->{severity}<=>$a->{severity} || lc($a->{path}) cmp lc($b->{path})}@top; splice(@top,12) if @top>12; my $score=$total ? (100-int(($risk/($total*6))*100)) : 100; $score=0 if $score<0; return {total_differences=>$total,parity_score=>$score,risk_score=>$risk,areas=>\%areas,statuses=>\%statuses,top_risks=>\@top};} my $artifact=artifact_for($run,$file_comparison_name,'dx-file-diff.csv'); return unless $artifact;
  my $file="$data/reports/$run->{id}/$artifact->{stored}"; open my $fh,'<',$file or return; <$fh>; my(%areas,%statuses); my @top; my $total=0; my $risk=0;
  my %weights=('Permission sets & access'=>5,'Field-level settings'=>4,'Widgets'=>3,'Page layouts'=>3,'Metadata configuration'=>2,'Other configuration'=>1);
  while(my $line=<$fh>){$line =~ s/[\r\n]+$//; next unless $line =~ /^\"((?:\"\"|[^\"])*)\",\"((?:\"\"|[^\"])*)\"$/; my($status,$path)=($1,$2); $status =~ s/\"\"/\"/g; $path =~ s/\"\"/\"/g; next if $status eq 'Same'; my $area=configuration_area($path); $areas{$area}++; $statuses{$status}++; $total++; my $severity=$weights{$area}||1; $severity++ if $status eq 'Missing in target'; $risk+=$severity; push @top,{path=>$path,status=>$status,configuration_area=>$area,severity=>$severity};}
  close $fh; @top=sort{$b->{severity}<=>$a->{severity} || lc($a->{path}) cmp lc($b->{path})}@top; splice(@top,12) if @top>12; my $score=$total ? (100-int(($risk/($total*6))*100)) : 100; $score=0 if $score<0; return {total_differences=>$total,parity_score=>$score,risk_score=>$risk,areas=>\%areas,statuses=>\%statuses,top_risks=>\@top};
}
sub rule_based_insights {
  my($dashboard,$run)=@_; my $permissions=$dashboard->{areas}{'Permission sets & access'}||0; my $fields=$dashboard->{areas}{'Field-level settings'}||0; my $layouts=$dashboard->{areas}{'Page layouts'}||0; my $missing=$dashboard->{statuses}{'Missing in target'}||0; my @insights;
  push @insights, $permissions ? "$permissions permission and access difference(s) need review first because they can affect user access." : 'No permission or access differences were detected.';
  push @insights, $fields ? "$fields field-level setting difference(s) may affect validation, requiredness, or field security." : 'No field-level setting differences were detected.';
  push @insights, $layouts ? "$layouts page-layout difference(s) may change field placement or user experience." : 'No page-layout differences were detected.';
  push @insights, $missing ? "$missing entry or entries are missing in $run->{target}; validate whether they must be deployed or intentionally excluded." : "No entries are missing in $run->{target}.";
  return \@insights;
}
sub working_day_cutoff {
  my($days)=@_; my $cursor=int(time); my $count=0;
  while($count<$days){my $weekday=(gmtime($cursor))[6]; $count++ if $weekday != 0 && $weekday != 6; $cursor-=24*60*60 unless $count >= $days;}
  return $cursor;
}
sub summary_difference_total { my($summary)=@_; return 0 unless $summary; return ($summary->{changed}||0)+($summary->{added}||0)+($summary->{removed}||0); }
sub json_file { my($file)=@_; open my $fh,'<',$file or return; local $/; my $value=eval{decode_json(<$fh>)}; close $fh; return $value; }
sub local_watchdog_status { return json_file("$data/watchdog-status.json") || {status=>'not configured'}; }
sub process_id_from_file { my($file)=@_; open my $fh,'<',$file or return; my $pid=<$fh>; close $fh; $pid//=q{}; $pid =~ s/\s+//g; return $pid =~ /^\d+$/ ? int($pid) : undef; }
sub active_run_summary {
  opendir my $dh,"$data/history" or return; my @running;
  for my $entry(grep{/^[a-f0-9]{64}\.json$/}readdir $dh){my $run=load_run($entry =~ s/\.json$//r) or next; push @running,$run if $run->{status} eq 'running';}
  closedir $dh; @running=sort{($b->{started_epoch}||0)<=>($a->{started_epoch}||0)}@running; my $run=$running[0] or return; return {id=>$run->{id},source=>$run->{source},target=>$run->{target},status=>$run->{status}};
}
sub utility_health {
  my $watchdog=local_watchdog_status(); my $watchdog_pid=process_id_from_file("$data/watchdog.pid"); my $server_pid=process_id_from_file("$data/server.pid");
  opendir my $dh,"$data/history" or return {status=>'online',version=>$release_version,build=>$build_label,checked_at=>scalar gmtime,uptime_seconds=>int(time-$server_started),watchdog=>$watchdog,watchdog_pid=>$watchdog_pid,server_pid=>$server_pid,monitoring=>'External uptime monitoring is not configured.'}; my($completed,$failed)=(0,0);
  for my $entry(grep{/^[a-f0-9]{64}\.json$/}readdir $dh){my $run=load_run($entry =~ s/\.json$//r) or next; $completed++ if $run->{status} eq 'completed'; $failed++ if $run->{status} eq 'failed';} closedir $dh;
  my($dx_available)=dx_command(); return {status=>($dx_available && dx_runner() ? 'online' : 'degraded'),version=>$release_version,build=>$build_label,checked_at=>scalar gmtime,uptime_seconds=>int(time-$server_started),vault_dx_available=>$dx_available,completed_runs=>$completed,failed_runs=>$failed,watchdog=>$watchdog,watchdog_pid=>$watchdog_pid,server_pid=>$server_pid,current_run=>scalar active_run_summary(),monitoring=>'External uptime monitoring is not configured; downtime cannot be measured reliably yet.'};
}
sub downtime_report {
  my $health=utility_health(); return {report_type=>'utility_downtime',status=>'not_configured',generated_at=>scalar gmtime,measurement_window=>'Current process lifetime',process_uptime_seconds=>$health->{uptime_seconds},observed_downtime_seconds=>undef,availability_percent=>undef,failed_comparison_runs=>$health->{failed_runs}||0,message=>'External uptime monitoring is not configured. The utility can report its current process uptime and failed comparison jobs, but cannot calculate historical downtime until an approved monitor provides availability events.'};
}
sub trend_scope_summary {
  my($run)=@_; my @scope=@{$run->{requested_scope}||[]}; my %labels=(permissions=>'Permissions & access',metadata=>'Metadata configuration',fields=>'Field-level settings',layouts=>'Page layouts',widgets=>'Widgets',objects=>'Objects',object_types=>'Object types',workflows=>'Workflows',lifecycles=>'Lifecycles',picklists=>'Picklists',validation_rules=>'Validation rules',tabs=>'Tabs',reports=>'Reports',dashboards=>'Dashboards',security_profiles=>'Security profiles',native_vault_compare=>'Native Vault Compare'); my @labels=map{$labels{$_}||$_}@scope; my $all=(grep{$_ ne 'native_vault_compare'}@scope) == 15; my $count=scalar @scope; my $description=$count ? ($all ? "$count — All components: ".join(', ',@labels) : "$count — ".join(', ',@labels)) : '0 — None'; return {count=>$count,components=>\@labels,all_components=>$all?JSON::PP::true:JSON::PP::false,display=>$description};
}
sub working_day_trend {
  my($run,$days)=@_; my $cutoff=working_day_cutoff($days); opendir my $dh,"$data/history" or return {days=>$days,runs=>[]}; my @all;
  for my $entry(grep{/^[a-f0-9]{64}\.json$/}readdir $dh){my $candidate=load_run($entry =~ s/\.json$//r) or next; next unless $candidate->{status} eq 'completed' && ($candidate->{source}//'') eq ($run->{source}//'') && ($candidate->{target}//'') eq ($run->{target}//'') && $candidate->{summary}; push @all,$candidate;}
  closedir $dh; @all=sort{($a->{created_epoch}||0)<=>($b->{created_epoch}||0)}@all; my @runs;
  for my $index(0..$#all){my $candidate=$all[$index]; next unless ($candidate->{created_epoch}||0) >= $cutoff; my $total=summary_difference_total($candidate->{summary}); my $previous=$index ? summary_difference_total($all[$index-1]{summary}) : undef; my $completed_epoch=$candidate->{finished_epoch}||$candidate->{created_epoch}; my $duration=($candidate->{started_epoch}&&$completed_epoch)?int($completed_epoch-$candidate->{started_epoch}):undef; push @runs,{id=>$candidate->{id},completed_at=>scalar gmtime($completed_epoch),duration_seconds=>$duration,scope=>trend_scope_summary($candidate),total_differences=>$total,changed=>$candidate->{summary}{changed}||0,missing=>$candidate->{summary}{removed}||0,added=>$candidate->{summary}{added}||0,delta_from_previous=>defined $previous ? $total-$previous : undef};}
  return {days=>$days,source=>$run->{source},target=>$run->{target},runs=>\@runs};
}
sub run_dx_collection {
  my($run,$source_session,$target_session)=@_; my $runner=dx_runner() or die 'Vault DX runner is not installed on this utility host.'; my($available,$binary)=dx_command(); die 'Vault DX CLI is not installed on this utility host.' unless $available;
  my $job="$data/workspaces/$run->{id}"; my($source_dir,$target_dir)=("$job/source","$job/target"); make_path($source_dir,$target_dir); my $phase_file="$job/phase"; write_worker_phase($phase_file,"Preparing read-only Vault DX pull for $run->{source}."); add_event($run->{id},"Created isolated $run->{source} and $run->{target} workspaces."); add_event($run->{id},"Starting read-only Vault DX pull for $run->{source}.");
  # Explicitly pass the detected binary to the adapter. The utility's local
  # installation is intentionally not required to be on the host PATH.
  local $ENV{VAULT_DX_BIN}=$binary;
  local $ENV{VAULT_DX_HOME}="$job/vault-home";
  local $ENV{VAULT_DX_SOURCE_USER}=$source_session->{username};
  local $ENV{VAULT_DX_TARGET_USER}=$target_session->{username};
  local $ENV{VAULT_PARITY_PHASE_FILE}=$phase_file;
  local $ENV{VAULT_PARITY_SOURCE_NAME}=$run->{source};
  local $ENV{VAULT_PARITY_TARGET_NAME}=$run->{target};
  my $err=gensym; my $pid=open3(my $in,my $out,$err,$runner,$source_session->{url},$target_session->{url},$source_dir,$target_dir); print $in "$source_session->{session}\n$target_session->{session}\n"; close $in; local $/; my $output=<$out>//''; my $errors=<$err>//''; waitpid($pid,0); my $exit=$?>>8;
  if($exit){
    remove_tree($job);
    # DX diagnostics can identify a missing CLI, failed login, or missing read
    # permission. Keep one normalized line only; credentials are never echoed.
    $errors =~ s/[\r\n]+/ /g; $errors =~ s/\s+/ /g; $errors =~ s/^\s+|\s+$//g;
    $errors =~ s/\Q$source_session->{session}\E/[redacted]/g if length $source_session->{session};
    $errors =~ s/\Q$target_session->{session}\E/[redacted]/g if length $target_session->{session};
    $errors=substr($errors,0,500);
    die $errors ? "Vault DX collection failed: $errors" : "Vault DX collection failed (exit code $exit). Confirm DX login, API access, and read permissions.";
  }
  add_event($run->{id},"$run->{source} pull completed; $run->{target} pull completed."); write_worker_phase($phase_file,'Comparing raw Vault DX export files.'); add_event($run->{id},'Comparing raw Vault DX export files and creating the file manifest.'); my $latest=load_run($run->{id}) || $run; create_dx_diff($latest,$source_dir,$target_dir); write_worker_phase($phase_file,'Normalizing MDL components and properties.'); add_event($run->{id},'Normalizing MDL components and properties into component-level records.'); create_normalized_diff($latest,$source_dir,$target_dir); write_worker_phase($phase_file,'Writing review workbook with insights, raw data, and component-family tabs.'); add_event($run->{id},'Writing review workbook with insights, raw data, and component-family tabs.'); my $workbook_error=create_review_workbook($latest); add_event($run->{id},"Review workbook unavailable: $workbook_error") if $workbook_error; write_worker_phase($phase_file,'Writing comparison reports and removing temporary workspaces.'); add_event($run->{id},'Writing normalized JSON and CSV reports.'); remove_tree($job); $latest->{status}='completed'; $latest->{finished_epoch}=int(time); $latest->{message}='Vault DX configuration pull and normalized component/property comparison completed.'; $latest->{required_action}=undef; push @{$latest->{events}}, {at=>scalar gmtime,message=>'Comparison completed; reports are ready and temporary workspaces were removed.'}; save_run($latest);
}
sub start_dx_collection {
  my($run,$source_session,$target_session)=@_; my $pid=fork(); die 'Unable to start Vault DX comparison worker.' unless defined $pid; return $pid if $pid;
  $SIG{CHLD} = 'DEFAULT';
  eval { run_dx_collection($run,$source_session,$target_session); 1 } or do { my $error=$@ || 'Vault DX collection failed.'; my $latest=load_run($run->{id}) || $run; $latest->{status}='failed'; $latest->{finished_epoch}=int(time); $latest->{message}=$error; $latest->{required_action}='Review Vault DX installation, authentication, and service-account permissions.'; push @{$latest->{events}}, {at=>scalar gmtime,message=>'DX collection failed; temporary workspaces were removed.'}; save_run($latest); };
  exit 0;
}
sub refresh_worker_status {
  my($run)=@_; return unless $run->{status} eq 'running' && $run->{worker_pid}; collect_worker_phase_events($run); return if kill 0,$run->{worker_pid};
  $run->{status}='failed'; $run->{finished_epoch}=int(time); $run->{message}='Vault DX worker stopped before reporting a result.'; $run->{required_action}='Review the comparison activity and utility host logs.'; push @{$run->{events}}, {at=>scalar gmtime,message=>'DX worker is no longer running.'}; save_run($run);
}
sub comparison_estimate {
  my($source,$target)=@_; opendir my $dh,"$data/history" or return (900,'based on the conservative first-run estimate'); my @durations;
  for my $entry(grep{/^[a-f0-9]{64}\.json$/}readdir $dh){my $prior=load_run($entry =~ s/\.json$//r) or next; next unless $prior->{status} eq 'completed' && ($prior->{source}//'') eq $source && ($prior->{target}//'') eq $target; my $finished=$prior->{finished_epoch} || (stat("$data/history/$entry"))[9]; my $seconds=($prior->{started_epoch} && $finished) ? int($finished-$prior->{started_epoch}) : 0; push @durations,$seconds if $seconds > 0 && $seconds <= 3600;}
  closedir $dh; return (900,'based on the conservative first-run estimate') unless @durations; @durations=sort{$a<=>$b}@durations; @durations=@durations[-5..-1] if @durations>5; my $sum=0; $sum+=$_ for @durations; my $estimate=int($sum/@durations+.5); return ($estimate,"based on ".scalar(@durations)." completed matching run".(@durations==1?'':'s'));
}
sub run_status { my($r)=@_; refresh_worker_status($r); my $finished=$r->{finished_epoch}; $finished=(stat("$data/history/$r->{id}.json"))[9] if !defined $finished && $r->{status} ne 'running'; my $elapsed=$r->{started_epoch} ? int(($r->{status} eq 'running' ? time : ($finished||time))-$r->{started_epoch}) : undef; my $remaining=defined $elapsed && $r->{status} eq 'running' ? ($r->{estimated_seconds}>$elapsed ? $r->{estimated_seconds}-$elapsed : 0) : undef; my $details_available=artifact_for($r,$file_comparison_name,'dx-file-diff.csv',$property_comparison_json_name,'normalized-component-diff.json'); my $stage=worker_phase($r); return {id=>$r->{id},status=>$r->{status},created_at=>$r->{created_at},created_epoch=>($r->{created_epoch}||$r->{started_epoch}),source=>$r->{source},target=>$r->{target},message=>$r->{message},summary=>$r->{summary},details_available=>$details_available?JSON::PP::true:JSON::PP::false,events=>$r->{events}||[],current_stage=>$stage,elapsed_seconds=>$elapsed,estimated_remaining_seconds=>$remaining,estimated_seconds=>$r->{estimated_seconds},estimate_basis=>($r->{estimate_basis}||'based on the conservative first-run estimate'),worker_alive=>($r->{status} eq 'running' && $r->{worker_pid})?JSON::PP::true:JSON::PP::false,artifacts=>public_artifacts($r),required_action=>$r->{required_action}}; }
sub api {
  my($c,$method,$path,$body)=@_; my $p=eval{decode_json($body)}||{}; clean_expired_data();
  if($method eq 'GET' && $path eq '/api/capabilities'){my($available,$binary)=dx_command(); json_reply($c,'200 OK',{vault_dx_available=>$available,vault_dx_binary=>$binary,vault_dx_runner_available=>dx_runner()?JSON::PP::true:JSON::PP::false,native_compare_mode=>'workbook_upload_required',retention_days=>7,max_retained_reports=>$max_retained_runs}); return;}
  if($method eq 'GET' && $path eq '/api/health'){json_reply($c,'200 OK',utility_health()); return;}
  if($method eq 'POST' && $path eq '/api/restart'){my $peer=eval{$c->peerhost}||q{}; unless($peer =~ /^(?:127\.0\.0\.1|::1)$/){json_reply($c,'403 Forbidden',{error=>'Restart is available only from the local utility host.'}); return;} open my $fh,'>',"$data/restart-request.json" or do{json_reply($c,'500 Internal Server Error',{error=>'Unable to queue a local restart.'}); return;}; print $fh encode_json({requested_at=>scalar gmtime,requested_by=>$peer}); close $fh; json_reply($c,'202 Accepted',{accepted=>JSON::PP::true,message=>'Utility restart queued. The local watchdog will restart the managed server at its next check.'}); return;}
  if($method eq 'GET' && $path eq '/api/downtime'){json_reply($c,'200 OK',downtime_report()); return;}
  if($method eq 'GET' && $path eq '/api/saved-environments'){json_reply($c,'200 OK',{environments=>saved_environments()}); return;}
  if($method eq 'POST' && $path eq '/api/activity'){my $actor=activity_actor($p->{actor_name}); unless($actor){json_reply($c,'400 Bad Request',{error=>'Enter a name for activity tracking.'}); return;} record_usage_activity($p); json_reply($c,'201 Created',{accepted=>JSON::PP::true}); return;}
  if($method eq 'POST' && $path eq '/api/connect'){eval{my $id=vault_auth($p); my $saved=save_successful_environment($p); record_usage_activity({actor_name=>$p->{actor_name},action=>($p->{connection_role}//'') eq 'sit' ? 'connect_source' : 'connect_target'}); json_reply($c,'200 OK',{ok=>JSON::PP::true,connection_id=>$id,environment=>$p->{name},saved_environments=>$saved||saved_environments()});1} or do{my $e=$@; $e =~ s/\s+at\s+\S+\s+line\s+\d+.*$//s; json_reply($c,'401 Unauthorized',{ok=>JSON::PP::false,error=>$e});}; return;}
  if($method eq 'POST' && $path eq '/api/manual-runs'){
    my $source=$p->{source}{name}//''; my $target=$p->{target}{name}//'';
    unless($source =~ /\S/ && $target =~ /\S/){json_reply($c,'400 Bad Request',{error=>'Enter both source and target environment names.'}); return;}
    my $id=sha256_hex(time.rand.$source.$target);
    my $run={id=>$id,created_at=>scalar gmtime,created_epoch=>int(time),source=>$source,target=>$target,requested_scope=>['native_vault_compare'],result_type=>'Differences only',detail=>'Complex',status=>'awaiting_artifacts',message=>'Manual comparison run created. Upload the official Vault Compare Excel workbook and optional error CSV.',required_action=>'Upload one or more native Vault Compare artifacts.',events=>[{at=>scalar gmtime,message=>'Manual artifact comparison run created.'}],artifacts=>[]};
    save_run($run); json_reply($c,'201 Created',run_status($run)); return;
  }
  if($method eq 'POST' && $path eq '/api/compare'){
    my %known_scope=map{$_=>1}qw(permissions metadata fields layouts widgets objects object_types workflows lifecycles picklists validation_rules tabs reports dashboards security_profiles); my @scope=ref($p->{scope}) eq 'ARRAY' ? @{$p->{scope}} : (); my %unique_scope; @scope=grep{$known_scope{$_} && !$unique_scope{$_}++}@scope;
    unless(@scope){json_reply($c,'400 Bad Request',{error=>'Select at least one configuration area before starting the comparison.'}); return;}
    my($source_id,$target_id)=($p->{source_connection_id}//'',$p->{target_connection_id}//''); unless($sessions{$source_id} && $sessions{$target_id}){json_reply($c,'409 Conflict',{error=>'Both Vault connections must be verified again before comparison.'}); return;}
    my($dx_available)=dx_command(); my $runner=dx_runner(); my $id=sha256_hex(time.rand.$source_id.$target_id); my($estimated_seconds,$estimate_basis)=comparison_estimate($p->{source}{name},$p->{target}{name});
    my $can_collect=$dx_available && $runner;
    my $message=$can_collect ? 'Vault DX collection started. Pulling both environments into isolated workspaces.' : (!$dx_available ? 'Vault DX CLI is not installed on this utility host. Install the Veeva-approved CLI, then rerun the comparison.' : 'Vault DX runner is not installed or executable on this utility host.');
    my $required_action=$can_collect ? undef : (!$dx_available ? 'Install Vault DX and provide an approved service-account access token for both Vaults.' : 'Install the read-only Vault DX runner.');
    my $run={id=>$id,created_at=>scalar gmtime,created_epoch=>int(time),started_epoch=>int(time),estimated_seconds=>$estimated_seconds,estimate_basis=>$estimate_basis,source=>$p->{source}{name},target=>$p->{target}{name},requested_by=>activity_actor($p->{actor_name}),requested_scope=>\@scope,result_type=>$p->{result_type}||'Differences only',detail=>$p->{detail}||'Complex',status=>$can_collect?'running':'blocked',message=>$message,required_action=>$required_action,events=>[{at=>scalar gmtime,message=>$can_collect ? 'DX comparison job accepted and queued for '.join(', ',@scope).'.' : 'DX comparison could not start.'}],artifacts=>[]}; save_run($run); record_usage_activity({actor_name=>$p->{actor_name},action=>'compare_started',run_id=>$id}); if($can_collect){$run->{worker_pid}=start_dx_collection($run,$sessions{$source_id},$sessions{$target_id}); save_run($run);} json_reply($c,'202 Accepted',run_status($run)); return;
  }
  if($method eq 'POST' && $path =~ m{^/api/runs/([a-f0-9]{64})/audit-records$}){
    my $run=load_run($1); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;}
    my $source_rows=ref($p->{source_records}) eq 'ARRAY' ? $p->{source_records} : (ref($p->{source_audit}) eq 'ARRAY' ? $p->{source_audit} : []);
    my $target_rows=ref($p->{target_records}) eq 'ARRAY' ? $p->{target_records} : (ref($p->{target_audit}) eq 'ARRAY' ? $p->{target_audit} : []);
    unless(@$source_rows || @$target_rows){json_reply($c,'400 Bad Request',{error=>'Provide approved source_records and/or target_records audit arrays.'}); return;}
    if(@$source_rows + @$target_rows > 50000){json_reply($c,'413 Payload Too Large',{error=>'Audit ingestion is limited to 50,000 records per request.'}); return;}
    my $records=normalized_records($run); unless($records){json_reply($c,'409 Conflict',{error=>'A normalized comparison must be available before audit data can be matched.'}); return;}
    apply_audit_records($records,$source_rows,$target_rows); save_normalized_records($run,$records,'Normalized component and property diff with approved audit attribution');
    my $workbook_error=create_review_workbook($run); push @{$run->{events}},{at=>scalar gmtime,message=>'Matched approved audit records to normalized comparison differences: '.scalar(@$source_rows).' source and '.scalar(@$target_rows).' target records.'.($workbook_error ? ' Review workbook refresh was skipped: '.$workbook_error : q{})};
    $run->{audit_attribution}={source_records=>scalar(@$source_rows),target_records=>scalar(@$target_rows),matched_at=>scalar gmtime,retention=>'Stored only with this comparison run and removed with seven-day run retention.'}; save_run($run); json_reply($c,'200 OK',run_status($run)); return;
  }
  if($method eq 'POST' && $path =~ m{^/api/runs/([a-f0-9]{64})/artifacts$}){
    my $run=load_run($1); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;} my $name=basename($p->{name}//''); my $encoded=$p->{content_base64}//'';
    unless($name =~ /^[A-Za-z0-9][A-Za-z0-9._ -]{0,120}\.(xlsx|csv)$/i && $encoded =~ /^[A-Za-z0-9+\/=\r\n]+$/){json_reply($c,'400 Bad Request',{error=>'Upload a valid .xlsx or .csv comparison artifact.'}); return;}
    require MIME::Base64; my $bytes=eval{MIME::Base64::decode_base64($encoded)}; unless(defined $bytes && length($bytes)<=25*1024*1024){json_reply($c,'400 Bad Request',{error=>'Artifact must be no larger than 25 MB.'}); return;}
    my $folder="$data/reports/$run->{id}"; make_path($folder); my $stored=time.'-'.$name; open my $fh,'>',"$folder/$stored" or die 'Unable to save artifact'; binmode $fh; print $fh $bytes; close $fh;
    push @{$run->{artifacts}},{name=>$name,stored=>$stored,bytes=>length($bytes),kind=>$name =~ /\.csv$/i ? 'Native Compare error log' : 'Native Vault Compare workbook'}; my $records=$name =~ /\.xlsx$/i ? native_workbook_records("$folder/$stored") : []; if(@$records){save_normalized_records($run,$records,'Normalized native Vault Compare workbook'); $run->{status}='completed'; $run->{finished_epoch}=int(time); $run->{message}='Native Vault Compare workbook parsed into normalized component and property differences.'; $run->{required_action}=undef; push @{$run->{events}},{at=>scalar gmtime,message=>'Parsed '.scalar(@$records).' native workbook records into normalized raw data.'};}else{$run->{status}='report_attached'; $run->{message}='Native comparison artifact attached. Upload an official .xlsx workbook with recognizable component and status columns to populate detailed normalized results.';} save_run($run); json_reply($c,'201 Created',run_status($run)); return;
  }
  if($method eq 'GET' && $path =~ m{^/api/runs/([a-f0-9]{64})$}){my $run=load_run($1); $run ? json_reply($c,'200 OK',run_status($run)) : json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;}
  if($method eq 'GET' && $path =~ m{^/api/runs/([a-f0-9]{64})/dashboard$}){my $run=load_run($1); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;} my $dashboard=dashboard_data($run); $dashboard ? json_reply($c,'200 OK',$dashboard) : json_reply($c,'404 Not Found',{error=>'No Vault DX difference artifact is available for this comparison.'}); return;}
  if($method eq 'GET' && $path =~ m{^/api/runs/([a-f0-9]{64})/trend/([1-7])$}){my($id,$days)=($1,int($2)); my $run=load_run($id); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;} json_reply($c,'200 OK',working_day_trend($run,$days)); return;}
  if($method eq 'POST' && $path =~ m{^/api/runs/([a-f0-9]{64})/insights$}){my $run=load_run($1); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;} my $dashboard=dashboard_data($run); unless($dashboard){json_reply($c,'404 Not Found',{error=>'No Vault DX difference artifact is available for this comparison.'}); return;} json_reply($c,'200 OK',{provider=>'Rule-based analysis',advisory=>JSON::PP::true,insights=>rule_based_insights($dashboard,$run)}); return;}
  if($method eq 'GET' && $path =~ m{^/api/runs/([a-f0-9]{64})/differences/(all|complete|changed|missing|added|same|recent|recent48)/(\d+)(?:\?area=([^&]+))?$}){my($id,$filter,$offset,$area)=($1,$2,$3,$4); $area=url_decode(defined $area ? $area : 'all'); my %known_areas=map{$_=>1}('all','Permission sets & access','Field-level settings','Widgets','Page layouts','Metadata configuration','Other configuration'); my %known_components=map{$_=>1}('Object','Object type','Workflow','Lifecycle','Picklist','Validation rule','Tab','Report','Dashboard','Security profile','Permission set','Object field','Document field','Page layout','Widget'); unless($known_areas{$area} || ($area =~ /^component:(.+)$/ && $known_components{$1})){json_reply($c,'400 Bad Request',{error=>'Unknown configuration area or component family.'}); return;} my $run=load_run($id); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;} my $details=dx_differences($run,$filter,$area,$offset,100); $details ? json_reply($c,'200 OK',$details) : json_reply($c,'404 Not Found',{error=>'No Vault DX difference artifact is available for this comparison.'}); return;}
  if($method eq 'GET' && $path =~ m{^/api/runs/([a-f0-9]{64})/artifacts/([^?]+)$}){my($id,$stored)=($1,url_decode($2)); unless($stored =~ /^[A-Za-z0-9][A-Za-z0-9._ -]{0,120}$/){reply($c,'400 Bad Request','text/plain','Invalid artifact name'); return;} my $run=load_run($id); my($artifact)=$run ? grep{$_->{stored} eq $stored}@{$run->{artifacts}||[]} : (); unless($artifact){reply($c,'404 Not Found','text/plain','Artifact not found'); return;} my $file="$data/reports/$id/$stored"; open my $fh,'<',$file or do{reply($c,'404 Not Found','text/plain','Artifact not found'); return;}; binmode $fh; local $/; my $bytes=<$fh>; close $fh; $artifact->{download_count}=($artifact->{download_count}||0)+1; $artifact->{last_downloaded_at}=scalar gmtime; save_run($run); my($ext)=$stored =~ /\.([^.]+)$/; my $download_name=logical_artifact_name($artifact); reply($c,'200 OK',$types{lc($ext||'')}||'application/octet-stream',$bytes,"Content-Disposition: attachment; filename=\"$download_name\"\r\n"); return;}
  if($method eq 'GET' && $path =~ m{^/api/runs/([a-f0-9]{64})/differences/(all|complete|changed|missing|added|same|recent|recent48)/(\d+)/(50|100|all)(?:\?(.+))?$}){my($id,$filter,$offset,$requested_limit,$query)=($1,$2,$3,$4,$5); my($encoded_area)=($query||q{}) =~ /(?:^|&)area=([^&]*)/; my($encoded_search)=($query||q{}) =~ /(?:^|&)search=([^&]*)/; my $area=url_decode(defined $encoded_area ? $encoded_area : 'all'); my $search=url_decode(defined $encoded_search ? $encoded_search : q{}); my %known_areas=map{$_=>1}('all','Permission sets & access','Field-level settings','Widgets','Page layouts','Metadata configuration','Other configuration'); my %known_components=map{$_=>1}('Object','Object type','Workflow','Lifecycle','Picklist','Validation rule','Tab','Report','Dashboard','Security profile','Permission set','Object field','Document field','Page layout','Widget'); unless($known_areas{$area} || ($area =~ /^component:(.+)$/ && $known_components{$1})){json_reply($c,'400 Bad Request',{error=>'Unknown configuration area or component family.'}); return;} my $run=load_run($id); unless($run){json_reply($c,'404 Not Found',{error=>'Comparison run not found.'}); return;} my $limit=$requested_limit eq 'all' ? 10_000 : int($requested_limit); my $details=dx_differences($run,$filter,$area,$offset,$limit,$search); $details ? json_reply($c,'200 OK',$details) : json_reply($c,'404 Not Found',{error=>'No Vault DX difference artifact is available for this comparison.'}); return;}
  if($method eq 'GET' && $path eq '/api/history'){opendir my $dh,"$data/history"; my @runs=map{load_run($_ =~ s/\.json$//r)}grep{/\.json$/}readdir $dh; closedir $dh; @runs=sort{($b->{created_epoch}||$b->{started_epoch}||0) <=> ($a->{created_epoch}||$a->{started_epoch}||0) || (($b->{created_at}||'') cmp ($a->{created_at}||''))}grep{$_}@runs; json_reply($c,'200 OK',{runs=>[map{run_status($_)}@runs]}); return;}
  json_reply($c,'404 Not Found',{error=>'Unknown API route'});
}
unless($ENV{VAULT_PARITY_TEST_LIB}){
clean_expired_data();
# Exit cleanly when the local utility is restarted. This releases the listener
# and lets Perl END blocks flush diagnostics and coverage data before shutdown.
$SIG{TERM}=sub { exit 0 };
$SIG{INT}=sub { exit 0 };
my $server=IO::Socket::INET->new(LocalAddr=>'0.0.0.0',LocalPort=>$server_port,Type=>SOCK_STREAM,Reuse=>1,Listen=>20) or die "Cannot listen on $server_port: $!"; print "Vault Parity backend listening on $server_port\n";
my $handled_requests=0;
while(my $client=$server->accept()){my($method,$path,$body)=read_request($client); if($path =~ m{^/api/}){api($client,$method,$path,$body)}else{$path =~ s/\?.*//; $path='/index.html' if $path eq '/'; $path =~ s{\.\.}{}g; my $file="$root$path"; if(-f $file){open my $fh,'<',$file; binmode $fh; local $/; my $contents=<$fh>; close $fh; my($ext)=$file =~ /\.([^.]+)$/; reply($client,'200 OK',$types{lc($ext||'')}||'application/octet-stream',$contents)}else{reply($client,'404 Not Found','text/plain','Not found')}} close $client; $handled_requests++; last if $max_requests && $handled_requests >= $max_requests;}
}
