#!/usr/bin/env perl
use strict;
use warnings;
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

my ($input,$output,$source,$target,$summary_json)=@ARGV;
die "Usage: $0 INPUT.csv OUTPUT.xlsx SOURCE TARGET SUMMARY_JSON\n" unless defined $summary_json && -f $input;
my $summary=eval { decode_json($summary_json) } || {};
my $tmp=tempdir('vault-parity-xlsx-XXXXXX', TMPDIR=>1, CLEANUP=>1);
make_path("$tmp/_rels","$tmp/xl/_rels","$tmp/xl/worksheets");
my @sheets; my %family; my %status_sheets; my %status_counts; my $next_id=1; my $limit=1_048_576;
my @headers=('Configuration area','Component type','Component','Property','Source value','Target value','Status','Recommended action');

sub esc { my($v)=@_; $v//=q{}; $v =~ s/&/&amp;/g; $v =~ s/</&lt;/g; $v =~ s/>/&gt;/g; $v =~ s/"/&quot;/g; $v =~ s/'/&apos;/g; return $v; }
sub column_name { my($n)=@_; my $out=q{}; while($n){my $r=($n-1)%26; $out=chr(65+$r).$out; $n=int(($n-1)/26);} return $out; }
sub cell { my($col,$row,$value)=@_; return qq{<c r="}.column_name($col).qq{$row" t="inlineStr"><is><t xml:space="preserve">}.esc($value).qq{</t></is></c>}; }
sub formula_cell { my($col,$row,$formula,$value)=@_; return qq{<c r="}.column_name($col).qq{$row"><f>}.esc($formula).qq{</f><v>}.esc($value//q{}).qq{</v></c>}; }
sub add_sheet {
  my($name)=@_; my $id=$next_id++; my $path="$tmp/xl/worksheets/sheet$id.xml"; open my $fh,'>',$path or die "Unable to write worksheet";
  print $fh qq{<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>};
  my $sheet={id=>$id,name=>$name,path=>$path,fh=>$fh,row=>0}; push @sheets,$sheet; return $sheet;
}
sub write_row { my($sheet,$values)=@_; $sheet->{row}++; my $row=$sheet->{row}; my $fh=$sheet->{fh}; print $fh '<row r="'.$row.'">'; for my $i(0..$#$values){my $value=$values->[$i]; print $fh ref($value) eq 'HASH' ? formula_cell($i+1,$row,$value->{formula},$value->{value}) : cell($i+1,$row,$value);} print $fh '</row>'; return $row; }
sub start_data_sheet { my($name)=@_; my $sheet=add_sheet($name); $sheet->{data_sheet}=1; write_row($sheet,\@headers); return $sheet; }
sub csv_values { my($line)=@_; chomp $line; $line =~ s/\r$//; my @values=$line =~ /"((?:""|[^"])*)"(?:,|$)/g; s/""/"/g for @values; return \@values; }
sub family_name { my($type)=@_; $type||='Other configuration'; $type =~ s{[\\/*?:\[\]]}{ }g; $type =~ s/\s+/ /g; $type=substr($type,0,31); return $type || 'Other configuration'; }
sub status_bucket { my($status)=@_; $status//=q{}; return 'Same' if $status eq 'Same'; return 'Changed' if $status eq 'Changed'; return 'Missing in source' if $status eq 'Added in target' || $status =~ /^Missing in source$/i; return 'Additional in source' if $status eq 'Missing in target' || $status =~ /^Added in source$/i; return 'Changed'; }
sub excel_text { my($value)=@_; $value//=q{}; $value =~ s/"/""/g; return $value; }

my $base=add_sheet('Base');
my $raw=start_data_sheet('Raw data'); my $raw_part=1;
for my $definition (
  ['All differences','Differences'],
  ['Same','Same'],
  ['Changed','Changed'],
  ['Missing in source','Missing in source'],
  ['Additional in source','Additional in source'],
){$status_sheets{$definition->[0]}=start_data_sheet($definition->[1]);}

open my $input_fh,'<',$input or die "Unable to read normalized comparison CSV"; my $header=<$input_fh>; die "Normalized comparison CSV has no header" unless $header;
while(my $line=<$input_fh>){my $values=csv_values($line); next unless @$values; push @$values, q{} while @$values < @headers; splice @$values,@headers if @$values > @headers;
  if($raw->{row}>=$limit){$raw_part++; $raw=start_data_sheet("Raw data $raw_part");}
  write_row($raw,$values);
  my $bucket=status_bucket($values->[6]); $status_counts{$bucket}++;
  write_row($status_sheets{$bucket},$values);
  write_row($status_sheets{'All differences'},$values) unless $bucket eq 'Same';
  my $type=family_name($values->[1]); my $entry=$family{$type};
  if(!$entry || $entry->{sheet}{row}>=$limit){my $suffix=$entry ? ' '.(++$entry->{part}) : q{}; my $base=$type; $base=substr($base,0,31-length($suffix)); my $sheet=start_data_sheet($base.$suffix); $entry={sheet=>$sheet,part=>($entry ? $entry->{part} : 1)}; $family{$type}=$entry;}
  write_row($entry->{sheet},$values);
}
close $input_fh;
my $missing_label="Missing in $source"; my $additional_label="Additional in $source";
write_row($base,['Vault Parity comparison dashboard']);
write_row($base,['Source environment',$source]); write_row($base,['Target environment',$target]);
write_row($base,['Use the status totals below to open the matching comparison data. The dropdown changes the selected total and opens its filtered tab.']);
write_row($base,['Status','Items','Open details']);
my @dashboard=(
  ['All differences',($status_counts{'Changed'}||0)+($status_counts{'Missing in source'}||0)+($status_counts{'Additional in source'}||0),'All differences'],
  ['Same',$status_counts{'Same'}||0,'Same'],
  ['Changed',$status_counts{'Changed'}||0,'Changed'],
  [$missing_label,$status_counts{'Missing in source'}||0,'Missing in source'],
  [$additional_label,$status_counts{'Additional in source'}||0,'Additional in source'],
);
for my $item(@dashboard){my $target=$status_sheets{$item->[2]}; my $row=write_row($base,[$item->[0],$item->[1],'Open details']); push @{$base->{hyperlinks}}, {ref=>'C'.$row,target=>$target->{name}};}
my @dropdown_labels=map { $_->[0] } @dashboard;
my $dropdown_row=write_row($base,['Dashboard detail filter',$dropdown_labels[0],{formula=>'HYPERLINK(IF(B'.($base->{row}+1).'="'.excel_text($dropdown_labels[0]).'","#\'Differences\'!A1",IF(B'.($base->{row}+1).'="Same","#\'Same\'!A1",IF(B'.($base->{row}+1).'="Changed","#\'Changed\'!A1",IF(B'.($base->{row}+1).'="'.excel_text($missing_label).'","#\'Missing in source\'!A1","#\'Additional in source\'!A1")))),"Open selected details")',value=>'Open selected details'}]);
$base->{validations}=[{ref=>'B'.$dropdown_row,values=>\@dropdown_labels}];
my $selected_count_formula='IF(B'.$dropdown_row.'="'.excel_text($dropdown_labels[0]).'",'.(($status_counts{'Changed'}||0)+($status_counts{'Missing in source'}||0)+($status_counts{'Additional in source'}||0)).',IF(B'.$dropdown_row.'="Same",'.($status_counts{'Same'}||0).',IF(B'.$dropdown_row.'="Changed",'.($status_counts{'Changed'}||0).',IF(B'.$dropdown_row.'="'.excel_text($missing_label).'",'.($status_counts{'Missing in source'}||0).','.($status_counts{'Additional in source'}||0).'))))';
write_row($base,['Selected total',{formula=>$selected_count_formula,value=>(($status_counts{'Changed'}||0)+($status_counts{'Missing in source'}||0)+($status_counts{'Additional in source'}||0))}]);
write_row($base,['Workbook contents','Raw data contains every normalized component/property comparison. Status tabs contain the matching records. Component-family tabs provide a focused review with Excel filters.']);
write_row($base,['Component-family tabs','Open a component family for a filtered review.']);
for my $type(sort { lc($a) cmp lc($b) } keys %family){my $target=$family{$type}{sheet}; my $row=write_row($base,[$type,"Open $target->{name} tab"]); push @{$base->{hyperlinks}}, {ref=>'B'.$row,target=>$target->{name}};}
for my $sheet(@sheets){print {$sheet->{fh}} '</sheetData>'; if($sheet->{data_sheet} && $sheet->{row}>1){print {$sheet->{fh}} '<autoFilter ref="A1:'.column_name(scalar @headers).$sheet->{row}.'"/>';} if($sheet->{validations}){print {$sheet->{fh}} '<dataValidations count="'.scalar(@{$sheet->{validations}}).'">'; for my $validation(@{$sheet->{validations}}){my $options=join(',',map{excel_text($_)}@{$validation->{values}}); print {$sheet->{fh}} '<dataValidation type="list" allowBlank="0" showInputMessage="1" showErrorMessage="1" sqref="'.esc($validation->{ref}).'"><formula1>"'.esc($options).'"</formula1></dataValidation>';} print {$sheet->{fh}} '</dataValidations>';} if($sheet->{hyperlinks}){print {$sheet->{fh}} '<hyperlinks>'; for my $link(@{$sheet->{hyperlinks}}){print {$sheet->{fh}} '<hyperlink ref="'.esc($link->{ref}).'" location="&apos;'.esc($link->{target}).'&apos;!A1" display="Open tab"/>';} print {$sheet->{fh}} '</hyperlinks>';} print {$sheet->{fh}} '</worksheet>'; close $sheet->{fh};}

open my $content,'>',"$tmp/[Content_Types].xml" or die $!; print $content qq{<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>}.join(q{},map{qq{<Override PartName="/xl/worksheets/sheet$_->{id}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>}}@sheets).qq{</Types>}; close $content;
open my $root_rels,'>',"$tmp/_rels/.rels" or die $!; print $root_rels qq{<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>}; close $root_rels;
open my $workbook,'>',"$tmp/xl/workbook.xml" or die $!; print $workbook qq{<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>}.join(q{},map{qq{<sheet name="}.esc($_->{name}).qq{" sheetId="$_->{id}" r:id="rId$_->{id}"/>}}@sheets).qq{</sheets><calcPr calcId="171027" fullCalcOnLoad="1" forceFullCalc="1"/></workbook>}; close $workbook;
open my $rels,'>',"$tmp/xl/_rels/workbook.xml.rels" or die $!; print $rels qq{<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">}.join(q{},map{qq{<Relationship Id="rId$_->{id}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet$_->{id}.xml"/>}}@sheets).qq{</Relationships>}; close $rels;
unlink $output; system('sh','-c',"cd '$tmp' && zip -qr '$output' .") == 0 or die 'Unable to create comparison workbook';
print "$output\n";
