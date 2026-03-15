package main;
use strict;
use warnings;
use Blocking; # Lädt Blocking.pm in den main-Namespace

sub IPCAM_RTSP_Initialize($$) {
  my ($hash) = @_;
  $hash->{DefFn}    = "IPCAM_RTSP::Define";
  $hash->{UndefFn}  = "IPCAM_RTSP::Undef";
  $hash->{GetFn}    = "IPCAM_RTSP::Get";
  $hash->{AttrList} = "basicauth path query storage snapshots delay timestamp:0,1 " . $readingFnAttributes;
}

package IPCAM_RTSP;
use strict;
use warnings;

# Da wir innerhalb eines eigenen Packages sind, rufen wir FHEM-Funktionen 
# explizit über den main-Namespace auf, falls sie nicht importiert wurden.

sub Define($$) {
  my ($hash, $def) = @_;
  my @a = split("[ \t][ \t]*", $def);
  return "Usage: define <name> IPCAM_RTSP <cam-ip:port>" if(@a != 3);
  $hash->{AUTHORITY} = $a[2];
  $hash->{STATE}     = "Defined";
  $hash->{SEQ}       = 0;
  return undef;
}

sub Undef($$) {
  my ($hash) = @_;
  main::RemoveInternalTimer($hash);
  if($hash->{helper}{RUNNING_PID}) {
    main::BlockingKill($hash->{helper}{RUNNING_PID});
  }
  return undef;
}

sub Get($@) {
  my ($hash, @a) = @_;
  my $name = $hash->{NAME};
  my $arg = $a[1];

  if($arg eq "image") {
    $hash->{SEQ} = 0;
    PrepareSnapshot($hash);
    return undef;
  }
  return "Unknown argument $arg, choose one of image";
}

sub PrepareSnapshot {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  
  my $auth      = $hash->{AUTHORITY};
  my $path      = main::AttrVal($name, "path", "");
  my $query     = main::AttrVal($name, "query", "");
  my $basicauth = main::AttrVal($name, "basicauth", undef);
  
  my $url = "rtsp://";
  $url .= $basicauth . "@" if(defined($basicauth) && $basicauth ne "");
  $url .= $auth;
  $url .= "/" . $path if($path);
  $url .= "?" . $query if($query);

  my $storage = main::AttrVal($name, 'storage', "./www/snapshots");
  $storage =~ s/\/$//;
  
  if(!-d $storage) {
    main::Log3 $name, 3, "IPCAM_RTSP ($name) - creating storage directory $storage";
    eval { File::Path::make_path($storage) }; 
  }

  $hash->{SEQ}++;
  my $file = sprintf("%s_snapshot_%02d.jpg", $name, $hash->{SEQ});
  my $dest = "$storage/$file";

  my $params = join("|", $url, $dest, $name);
  
  main::Log3 $name, 4, "IPCAM_RTSP ($name) - Starting BlockingCall for $file";
  
  # HIER DIE KORREKTUR: main::BlockingCall nutzen
  $hash->{helper}{RUNNING_PID} = main::BlockingCall(
      "IPCAM_RTSP::ExecuteSnapshot", 
      $params, 
      "IPCAM_RTSP::SnapshotDone", 
      30, 
      "IPCAM_RTSP::Aborted", 
      $hash
  );
}

sub ExecuteSnapshot {
  my ($string) = @_;
  my ($url, $dest, $name) = split('\|', $string);
  
  # RTSP Grab via ffmpeg
  my $cmd = "ffmpeg -loglevel fatal -i '$url' -ss 0.5 -vframes 1 -y -r 1 '$dest' 2>&1";
  my $ret = qx($cmd);
  
  return join("|", $name, $dest, ($ret || "OK"));
}

sub SnapshotDone {
  my ($string) = @_;
  return if(!$string);
  
  my ($name, $dest, $ret) = split('\|', $string);
  my $hash = $main::defs{$name};
  return if(!$hash);

  delete($hash->{helper}{RUNNING_PID});

  if($ret ne "OK") {
    main::Log3 $name, 1, "IPCAM_RTSP ($name) - ffmpeg error: $ret";
    main::readingsSingleUpdate($hash, "state", "error", 1);
  } else {
    my $fileName = (split(/\//, $dest))[-1];
    main::readingsBeginUpdate($hash);
    main::readingsBulkUpdate($hash, "last", $fileName, 1);
    main::readingsBulkUpdate($hash, "state", "captured", 1);
    main::readingsEndUpdate($hash, 1);
  }
}

sub Aborted {
  my ($hash) = @_;
  return if(!$hash);
  delete($hash->{helper}{RUNNING_PID});
  main::Log3 $hash->{NAME}, 1, "IPCAM_RTSP - Snapshot process timed out.";
}

1;

