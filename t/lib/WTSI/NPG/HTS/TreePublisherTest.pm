package WTSI::NPG::HTS::TreePublisherTest;

use strict;
use warnings;

use English qw[-no_match_vars];
use File::Basename;
use File::Spec::Functions qw[abs2rel catfile];
use Log::Log4perl;
use Test::More;
use Test::Exception;
use File::Temp;

use base qw[WTSI::NPG::HTS::Test];

use WTSI::NPG::HTS::TreePublisher;
use WTSI::NPG::iRODS;

use JSON;

Log::Log4perl::init('./etc/log4perl_tests.conf');

my $pid          = $PID;
my $test_counter = 0;
my $data_path    = 't/data';
my $bin_path     = 'bin';
my $ILLUMINA     = 'illumina';

my $irods_tmp_coll;

sub setup_test : Test(setup) {
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);

  $irods_tmp_coll =
    $irods->add_collection("TreePublisherTest.$pid.$test_counter");
  $test_counter++;
}

sub teardown_test : Test(teardown) {
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);
  $irods->remove_collection($irods_tmp_coll);
}

sub publish_tree : Test(58) {
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);
  my $source_path = "$data_path/treepublisher";

  my $pub = WTSI::NPG::HTS::TreePublisher->new
    (irods            => $irods,
     source_directory => $source_path,
     dest_collection  => $irods_tmp_coll);

  my $obj_factory = WTSI::NPG::HTS::DefaultDataObjectFactory->new
    (irods => $pub->irods);

  my @files = grep { -f } $pub->list_directory($source_path, recurse => 1);

  my $primary_avus = sub {
    return ({attribute => 'primary', value => 'pvalue'})
  };
  my $secondary_avus = sub {
    return ({attribute => 'secondary', value => 'svalue'})
  };
  my $extra_avus = sub {
    return ({attribute => 'extra', value => 'evalue'})
  };

  my ($num_files, $num_processed, $num_errors) =
      $pub->publish_tree(\@files,
                         primary_cb   => $primary_avus,
                         secondary_cb => $secondary_avus,
                         extra_cb     => $extra_avus);

  my $num_expected = scalar @files;
  cmp_ok($num_errors,    '==', 0, 'No errors on publishing');
  cmp_ok($num_files, '==', $num_expected,
         'Found the expected number of files');
  cmp_ok($num_processed, '==', $num_expected,
         'Published the expected number of files');

  my @observed_paths = observed_data_objects($irods, $irods_tmp_coll,
                                             $irods_tmp_coll);
  my @expected_paths =('a/x/1.txt',
                       'a/x/2.txt',
                       'a/y/3.txt',
                       'a/y/4.txt',
                       'a/z/5.txt',
                       'a/z/6.txt',
                       'b/x/1.txt',
                       'b/x/2.txt',
                       'b/y/3.txt',
                       'b/y/4.txt',
                       'b/z/5.txt',
                       'b/z/6.txt',
                       'c/x/1.txt',
                       'c/x/2.txt',
                       'c/y/3.txt',
                       'c/y/4.txt',
                       'c/z/5.txt',
                       'c/z/6.txt');

  is_deeply(\@observed_paths, \@expected_paths,
            'Published correctly named files') or
              diag explain \@observed_paths;

  check_metadata($irods, map { catfile($irods_tmp_coll, $_) } @observed_paths);
}

# Related: npg-irods-python test_publish.test_publish_put_failure_fail_non_public
sub publish_tree_put_failure_fail_non_public : Test(7) {
  # Arrange
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);
  my $public = $WTSI::NPG::iRODS::PUBLIC_GROUP;
  my $read = $WTSI::NPG::iRODS::READ_PERMISSION;
  $irods->set_collection_permissions($read, $public, $irods_tmp_coll);
  system('ichmod', 'inherit', $irods_tmp_coll) == 0
    or die "Failed to enable inheritance on '$irods_tmp_coll'";

  my @parent_acl = $irods->get_collection_permissions($irods_tmp_coll);
  ok((grep { $_->{owner} eq $public && $_->{level} eq $read } @parent_acl),
     'Parent collection grants public read');

  my $source_path = "$data_path/treepublisher/a";
  my $dest_coll = "$irods_tmp_coll/publish_tree_put_failure_fail_non_public";
  my $child_coll = "$dest_coll/x";
  my $target = "$child_coll/1.txt";
  my $pub = WTSI::NPG::HTS::TreePublisher->new
    (irods            => $irods,
     source_directory => $source_path,
     dest_collection  => $dest_coll);

  # Match the restricted-access callback in npg_publish_tree.pl.
  my $restrict_access = sub {
    my ($obj) = @_;
    $obj->is_restricted_access(1);
    return ();
  };

  my $num_uploaded = 0;
  my @counts;
  {
    my $add_object = $irods->can('add_object');
    no warnings 'redefine';
    local *WTSI::NPG::iRODS::add_object = sub {
      my ($self, $file, $remote_path) = @_;
      my $uploaded = $add_object->(@_);
      if ($remote_path eq $target) {
        $num_uploaded++;
        die "Simulated upload failure after creating '$target'";
      }
      return $uploaded;
    };

    # Act
    @counts = $pub->publish_tree(["$source_path/x/1.txt"],
                                 secondary_cb => $restrict_access);
  }

  # Assert
  is($num_uploaded, 1, 'The real upload succeeded before the injected error');
  is_deeply(\@counts, [1, 1, 1], 'One file was attempted and reported failed');

  my $observer = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                       strict_baton_version => 0);
  ok($observer->is_object($target), 'Expect the failed publish to leave an object in iRODS');

  foreach my $coll ($dest_coll, $child_coll) {
    my @acl = $observer->get_collection_permissions($coll);
    ok(!(grep { $_->{owner} eq $public } @acl), "Expect no public ACL on '$coll'");
  }
  my @acl = $observer->get_object_permissions($target);
  ok(!(grep { $_->{owner} eq $public } @acl), "Expect no public ACL on '$target'");
}

sub npg_publish_tree_pl_metadata_from_stdin : Test(2) {
  my $source_path = "${data_path}/treepublisher";
  my @expected_avus = (  
    {attribute => 'attr1', value => 'val1', units => '1'},
    {attribute => 'attr2', value => 'val2', units => '2'}
  );

  my $metadata_text = JSON->new->utf8->encode(\@expected_avus);
  my $md_stdio = File::Temp->new(SUFFIX => ".json");
  my $metadata_file_in = $md_stdio->filename;
  print $md_stdio "${metadata_text}\n";

  my $script_args = "--collection ${irods_tmp_coll} " . 
                      "--source_directory ${source_path} -";
  ok(system("cat ${metadata_file_in} | " .
            "${bin_path}/npg_publish_tree.pl ${script_args}") == 0,
      'Script npg_publish_tree.pl with metadata in STDIN');

  my $irods = WTSI::NPG::iRODS->new;
  my $irods_coll = WTSI::NPG::iRODS::Collection->new($irods, $irods_tmp_coll);

  my @observed_avus = map{$irods_coll->get_avu($_->{attribute})} @expected_avus; 

  is_deeply(\@observed_avus, \@expected_avus,
            'Found expected avus from STDIN') or
              diag explain \@observed_avus;
}

sub npg_publish_tree_pl_metadata_from_stdin_plus_cmd : Test(1) {
  my $source_path = "${data_path}/treepublisher";
  my @attributes = (  
    {attribute => 'attr1', value => 'val1', units => q[]},
    {attribute => 'attr2', value => 'val2', units => q[]}
  );

  my $metadata_text = JSON->new->utf8->encode(\@attributes);
  my $md_stdio = File::Temp->new(SUFFIX => ".json");
  my $metadata_file_in = $md_stdio->filename;
  print $md_stdio "${metadata_text}\n";

  my $script_args = "--collection ${irods_tmp_coll} " .
                      "--source_directory ${source_path} " . 
                        "--metadata ${metadata_file_in} -";
  ok(system("cat ${metadata_file_in} | " .
            "${bin_path}/npg_publish_tree.pl ${script_args}") != 0, 
      'npg_publish_tree.pl with metadata in STDIN (STDIN and CMD clash)');
}

sub publish_tree_filter : Test(4) {
  my $irods = WTSI::NPG::iRODS->new(environment          => \%ENV,
                                    strict_baton_version => 0);
  my $source_path = "$data_path/treepublisher";

  my $pub = WTSI::NPG::HTS::TreePublisher->new
      (irods            => $irods,
       source_directory => $source_path,
       dest_collection  => $irods_tmp_coll);

  my $obj_factory = WTSI::NPG::HTS::DefaultDataObjectFactory->new
      (irods => $pub->irods);

  my @files = grep { -f } $pub->list_directory($source_path, recurse => 1);

  my ($num_files, $num_processed, $num_errors) =
      $pub->publish_tree(\@files,
                        filter => sub {
                          my ($f) = @_;
                          my ($n) = $f =~ m{(\d)[.]txt$}; # parse digit
                          # Return true (i.e. pass/include) for even numbers
                          return $n % 2 == 0;
                        });

  my $num_expected = 9;
  cmp_ok($num_errors,    '==', 0, 'No errors on publishing');
  cmp_ok($num_files, '==', $num_expected,
         'Found the expected number of files');
  cmp_ok($num_processed, '==', $num_expected,
         'Published the expected number of files');

  my @observed_paths = observed_data_objects($irods, $irods_tmp_coll,
                                             $irods_tmp_coll);
  my @expected_paths =('a/x/2.txt',
                       'a/y/4.txt',
                       'a/z/6.txt',
                       'b/x/2.txt',
                       'b/y/4.txt',
                       'b/z/6.txt',
                       'c/x/2.txt',
                       'c/y/4.txt',
                       'c/z/6.txt');

  is_deeply(\@observed_paths, \@expected_paths,
            'Published correctly filtered files') or
      diag explain \@observed_paths;
}

sub npg_publish_tree_pl_logconf : Test(1) {
  my $source_path = "$data_path/treepublisher";

  my @script_args = (
    q[--collection], $irods_tmp_coll,
    q[--source_directory], $source_path,
    q[--logconf], q[t/log4perl_test.conf]);
  ok(system("$bin_path/npg_publish_tree.pl", @script_args) == 0,
    'Correctly exited with logconf option');
}

sub observed_data_objects {
  my ($irods, $dest_collection, $root_collection) = @_;

  my ($observed_paths) = $irods->list_collection($root_collection, 'RECURSE');
  my @observed_paths = @{$observed_paths};
  @observed_paths = sort @observed_paths;
  @observed_paths = map { abs2rel($_, $root_collection) } @observed_paths;

  return @observed_paths;
}

sub check_metadata {
  my ($irods, @paths) = @_;

  foreach my $path (@paths) {
    my $obj = WTSI::NPG::HTS::DataObject->new($irods, $path);
    my $file_name = fileparse($obj->str);

    my %attrs = ('primary'   => 'pvalue',
                 'secondary' => 'svalue',
                 'extra'     => 'evalue');

    while (my ($attr, $value) = each %attrs) {
      ok($obj->get_avu($attr, $value), "$path has AVU '$attr' => '$value'");
    }
  }
}

1;
