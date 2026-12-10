package WTSI::NPG::HTS::PacBio::AnalysisMonitorTest;

use strict;
use warnings;

use English qw[-no_match_vars];
use File::Copy::Recursive qw(dircopy);
use File::Spec::Functions;
use File::Temp;
use JSON;
use Log::Log4perl;
use Test::HTTP::Server;
use Test::MockObject::Extends;
use Test::More;
use Test::Exception;
use URI;

use base qw[WTSI::NPG::HTS::Test];

BEGIN {
  Log::Log4perl->init('./etc/log4perl_tests.conf');
}

use WTSI::NPG::HTS::PacBio::Sequel::APIClient;
use WTSI::NPG::HTS::PacBio::AnalysisMonitor;

{
  package TestDB;
  use Moose;

  with 'npg_testing::db';
}

my $pid          = $PID;
my $test_counter = 0;
my $fixture_path = "t/fixtures";
my $db_dir       = File::Temp->newdir;

my $test_response =
  [
   {
    "subJobTypeId" => "cromwell.workflows.pb_demux_ccs",
    "name" => "TRAC-2-8046-Cell1_redo_demultiplex",
    "updatedAt" => "2024-04-08T16:39:32.434Z",
    "workflow" => "{}",
    "path" => "t/data/pacbio/analysis/0000019480",
    "state" => "SUCCESSFUL",
    "tags" => "",
    "uuid" => "41b9c9b0-5621-41d8-a373-e04a641ddb2b",
    "externalJobId" => "2a15bfd3-d378-4701-9dea-83d77c67a062",
    "jobStartedAt" => "2024-04-08T15:45:35.893Z",
    "applicationName" => "Demultiplex Barcodes",
    "projectId" => 1,
    "childJobsCount" => 0,
    "jobCompletedAt" => "2024-04-08T16:39:32.434Z",
    "jobTypeId" => "analysis",
    "id" => 19480,
    "smrtlinkVersion" => "13.0.0.207600",
    "comment" => "Description for job Run Analysis Application",
    "isNested" => "false",
    "createdAt" => "2024-04-08T15:45:34.218Z",
    "isActive" => "true",
    "isMultiJob" => "false",
    "jsonSettings" =>  "",
    "jobUpdatedAt" => "2024-04-08T16:39:32.434Z"
   }
  ];

my $server = Test::HTTP::Server->new;

# Handler for /QueryJobs
sub Test::HTTP::Server::Request::QueryJobs {
  my ($self) = @_;

  return to_json($test_response);
}

my $wh_schema;

my $irods_tmp_coll;

sub setup_databases : Test(startup) {
  my $wh_db_file = catfile($db_dir, 'ml_wh.db');
  $wh_schema = TestDB->new(sqlite_utf8_enabled => 1,
                           verbose             => 0)->create_test_db
    ('WTSI::DNAP::Warehouse::Schema', "$fixture_path/ml_warehouse",
     $wh_db_file);
}

sub teardown_databases : Test(shutdown) {
  $wh_schema->storage->disconnect;
}

sub setup_test : Test(setup) {
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);

  $irods_tmp_coll =
    $irods->add_collection("AnalysisPublisherTest.$pid.$test_counter");
  $test_counter++;
}

sub teardown_test : Test(teardown) {
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);
  $irods->remove_collection($irods_tmp_coll);
}

sub require : Test(1) {
  require_ok('WTSI::NPG::HTS::PacBio::Sequel::APIClient');
}


sub publish_completed_jobs : Test(3) {
  my $uri    = URI->new($server->uri . 'QueryJobs');
  my $client = WTSI::NPG::HTS::PacBio::Sequel::APIClient->new
     (default_interval => 10000,);
  $client->{'jobs_api_uri'} = $uri;

  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);
  my $dest_coll = $irods_tmp_coll;

  my $monitor = WTSI::NPG::HTS::PacBio::AnalysisMonitor->new
    (api_client         => $client,
     dest_collection    => $dest_coll,
     irods              => $irods,
     mlwh_schema        => $wh_schema,
     pipeline_name      => 'cromwell.workflows.pb_demux_ccs',
     task_name          => 'call-lima/execution',
     );

  my ($num_jobs, $num_processed, $num_errors) =
    $monitor->publish_analysed_cells;

  cmp_ok($num_jobs, '==', scalar @{$test_response}, 'Correct number of jobs');
  cmp_ok($num_processed, '==', $num_jobs, 'All jobs processed');
  cmp_ok($num_errors, '==', 0, 'No error in any job');
}

sub publish_analysed_cells_put_failure_fail_non_public : Test(3) {
  my @cases = (
    {
      label          => 'demultiplexing',
      id             => 19480,
      pipeline       => 'cromwell.workflows.pb_demux_ccs',
      task           => 'call-lima/execution',
      existing       => ['1_A01'],
      target         => ['1_A01', 'm84098_240322_112047_s1.bc2048--bc2048.bam'],
    },
    {
      label          => 'bulk IsoSeq',
      id             => 20156,
      pipeline       => 'cromwell.workflows.pb_segment_reads_and_isoseq',
      task           => 'outputs',
      existing       => ['1_A01'],
      target         => ['1_A01', '20156', '20156.m84047_240607_151621_s1.mapped.bam'],
    },
    {
      label          => 'single-cell IsoSeq',
      id             => 21851,
      pipeline       => 'cromwell.workflows.pb_segment_reads_and_sc_isoseq',
      task           => 'outputs',
      existing       => ['1_D01', '21851'],
      target         => ['1_D01', '21851', '21851.m84093_241025_215302_s4.scisoseq.mapped.bam'],
    },
  );
  my $public = $WTSI::NPG::iRODS::PUBLIC_GROUP;
  my $read = $WTSI::NPG::iRODS::READ_PERMISSION;

  foreach my $case (@cases) {
    subtest $case->{label} => sub {
      my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                        strict_baton_version => 0);
      my $parent = $irods->add_collection(catdir($irods_tmp_coll, $case->{id}));
      system('ichmod', '-r', $read, $public, $parent) == 0
        or die "Failed to grant public read on '$parent'";
      system('ichmod', '-r', 'inherit', $parent) == 0
        or die "Failed to enable inheritance on '$parent'";

      my $dest_coll = catdir($parent, 'run');
      my $existing = $irods->add_collection(catdir($dest_coll, @{$case->{existing}}));
      my @starting_acl = $irods->get_collection_permissions($existing);
      ok((grep { $_->{owner} eq $public && $_->{level} eq $read } @starting_acl),
         "Public read on '$existing' before publishing");

      my $tmpdir = File::Temp->newdir(TEMPLATE => './batch_tmp.XXXXXX');
      my $fixture_name = sprintf '%010d', $case->{id};
      my $analysis_path = catdir($tmpdir->dirname, $fixture_name);
      dircopy(catdir('t/data/pacbio/analysis', $fixture_name), $analysis_path)
        or die $!;

      my $client = Test::MockObject::Extends->new(
        WTSI::NPG::HTS::PacBio::Sequel::APIClient->new);
      $client->mock(query_analysis_jobs => sub {
        return [{id => $case->{id}, path => $analysis_path}];
      });

      my $target = catfile($dest_coll, @{$case->{target}});
      my $upload_client = Test::MockObject::Extends->new(
        WTSI::NPG::iRODS->new(environment          => \%ENV,
                             strict_baton_version => 0));
      my $add_object = $upload_client->can('add_object');
      my @acl_at_upload;
      my $num_uploaded = 0;
      $upload_client->mock(add_object => sub {
        my (undef, undef, $remote_path) = @_;
        my $uploaded = $add_object->(@_);
        if ($remote_path eq $target) {
          @acl_at_upload = $irods->get_object_permissions($target);
          $num_uploaded++;
          die "Simulated upload failure after creating '$target'";
        }
        return $uploaded;
      });

      my $monitor = WTSI::NPG::HTS::PacBio::AnalysisMonitor->new
        (api_client      => $client,
         dest_collection => $dest_coll,
         irods           => $upload_client,
         mlwh_schema     => $wh_schema,
         pipeline_name   => $case->{pipeline},
         task_name       => $case->{task},
         alt_tmpdir      => $tmpdir->dirname);
      my @counts = $monitor->publish_analysed_cells;

      is($num_uploaded, 1, 'The real BAM upload succeeded before the injected error');
      is_deeply(\@counts, [1, 0, 1], 'One analysis job reported a publish error');
      ok(@acl_at_upload && !(grep { $_->{owner} eq $public } @acl_at_upload),
         'Production BAM has no public ACL immediately after upload');

      my $observer = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                           strict_baton_version => 0);
      ok($observer->is_object($target), 'The failed publish left the BAM in iRODS')
        or return;
      my @final_acl = $observer->get_object_permissions($target);
      ok(!(grep { $_->{owner} eq $public } @final_acl),
         'Production BAM has no public ACL after the publish error');
    };
  }
}

1;
