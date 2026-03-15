##############################################################
# 99_myPHTV.pm
#
# Philips Smart TV Steuerung für FHEM
# Unterstützt Android TV API (Port 1926, HTTPS, Digest Auth)
# sowie ältere JointSpace-Modelle (Port 1925, HTTP, API v5)
#
# Funktionsumfang analog ioBroker.philips-tv (ohne Ambilight)
#
# Autor:   tompsg
# Version: 1.0.0
#
# Define:  define <name> myPHTV <ip> [<mac>]
# Pairing: set <name> pair
#          set <name> pairPin <pin>
##############################################################

package main;

use strict;
use warnings;
use LWP::UserAgent;
use HTTP::Request;
use JSON;
use MIME::Base64;
use Digest::MD5  qw(md5_hex);
use Digest::SHA  qw(sha1 hmac_sha1_base64 hmac_sha1);
use IO::Socket::INET;
use Time::HiRes  qw(gettimeofday);

##############################################################
# Konstanten
##############################################################

# Philips Pairing-Secret (reverse engineered, aus suborb/philips_android_tv + arzzen/philips-tv)
my $PHTV_SECRET = decode_base64('ZmVay1EQVFOaZhwQ4Kv81ypLAZNczV9sG4KkseXWn1NEk6cXmPKO/MCa9sryslvLCFMnNe4Z4CPXzToowvhHvA==');

# Mapping: FHEM-Befehlsname -> Philips API Key Name
my %PHTV_KEYS = (
    standby       => 'Standby',
    mute          => 'Mute',
    volumeUp      => 'VolumeUp',
    volumeDown    => 'VolumeDown',
    channelUp     => 'ChannelStepUp',
    channelDown   => 'ChannelStepDown',
    home          => 'Home',
    back          => 'Back',
    ok            => 'Confirm',
    up            => 'CursorUp',
    down          => 'CursorDown',
    left          => 'CursorLeft',
    right         => 'CursorRight',
    info          => 'Info',
    source        => 'Source',
    red           => 'RedColour',
    green         => 'GreenColour',
    yellow        => 'YellowColour',
    blue          => 'BlueColour',
    play          => 'Play',
    pause         => 'Pause',
    stop          => 'Stop',
    rewind        => 'Rewind',
    fastforward   => 'FastForward',
    record        => 'Record',
    options       => 'Options',
    subtitle      => 'Subtitle',
    teletext      => 'Teletext',
    dot           => 'Dot',
    enter         => 'Enter',
    exit          => 'Exit',
    menu          => 'List',
    tvguide       => 'TvGuide',
    philipsmenu   => 'PhilipsMenu',
    num0          => 'Digit0',
    num1          => 'Digit1',
    num2          => 'Digit2',
    num3          => 'Digit3',
    num4          => 'Digit4',
    num5          => 'Digit5',
    num6          => 'Digit6',
    num7          => 'Digit7',
    num8          => 'Digit8',
    num9          => 'Digit9',
    onlineServices => 'OnlineServices',
    smartTV        => 'ConnectAndDisconnect',
);

##############################################################
# Initialize
##############################################################

sub myPHTV_Initialize {
    my ($hash) = @_;

    $hash->{DefFn}       = 'myPHTV_Define';
    $hash->{UndefFn}     = 'myPHTV_Undefine';
    $hash->{SetFn}       = 'myPHTV_Set';
    $hash->{GetFn}       = 'myPHTV_Get';
    $hash->{AttrFn}      = 'myPHTV_Attr';
    $hash->{FW_detailFn} = 'myPHTV_FW_detailFn';

    $hash->{AttrList} =
        'pollingInterval ' .
        'macaddr ' .
        'wol_broadcast ' .
        'apiVersion:5,6 ' .
        'secret_device_id ' .
        'secret_username ' .
        'secret_password ' .
        'disable:1,0 ' .
        $readingFnAttributes;

    return undef;
}

##############################################################
# Define / Undefine
##############################################################

sub myPHTV_Define {
    my ($hash, $def) = @_;
    my @args = split /\s+/, $def;

    return 'Usage: define <name> myPHTV <ip> [<mac>]' if @args < 3;

    my $name = $args[0];
    my $ip   = $args[2];
    my $mac  = $args[3] // '';

    $hash->{IP}  = $ip;
    $hash->{MAC} = $mac if $mac;

    # Pairing-Hilfsvariablen
    $hash->{helper}{pairTimestamp} = '';
    $hash->{helper}{pairAuthKey}   = '';
    $hash->{helper}{channels}      = {};

    readingsSingleUpdate($hash, 'state',    'initialized', 1);
    readingsSingleUpdate($hash, 'presence', 'absent',      1);

    # Ersten Poll nach 3 Sekunden starten
    InternalTimer(gettimeofday() + 3, 'myPHTV_Poll', $hash, 0);

    return undef;
}

sub myPHTV_Undefine {
    my ($hash, $name) = @_;
    RemoveInternalTimer($hash);
    return undef;
}

##############################################################
# Attribut-Handler
##############################################################

sub myPHTV_Attr {
    my ($cmd, $name, $attr, $val) = @_;
    my $hash = $defs{$name};

    if ($attr eq 'pollingInterval') {
        RemoveInternalTimer($hash);
        InternalTimer(gettimeofday() + ($val // 10),
            'myPHTV_Poll', $hash, 0) unless IsDisabled($name);
    }

    if ($attr eq 'disable') {
        if ($cmd eq 'set' && $val) {
            RemoveInternalTimer($hash);
            readingsSingleUpdate($hash, 'state', 'disabled', 1);
        } else {
            InternalTimer(gettimeofday() + 2, 'myPHTV_Poll', $hash, 0);
        }
    }

    return undef;
}

##############################################################
# Polling
##############################################################

sub myPHTV_Poll {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    return if IsDisabled($name);

    my $interval = AttrVal($name, 'pollingInterval', 10);

    my ($err, $data) = myPHTV_Request($hash, 'GET', 'powerstate');

    if ($err) {
        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, 'state',    'absent');
        readingsBulkUpdate($hash, 'presence', 'absent');
        readingsEndUpdate($hash, 1);
    }
    else {
        my $ps    = $data->{powerstate} // 'Unknown';
        my $state = (lc($ps) eq 'on') ? 'on' : 'off';

        readingsBeginUpdate($hash);
        readingsBulkUpdate($hash, 'presence',   'present');
        readingsBulkUpdate($hash, 'powerstate', $ps);
        readingsBulkUpdate($hash, 'state',      $state);
        readingsEndUpdate($hash, 1);

        if ($state eq 'on') {
            _myPHTV_UpdateVolume($hash);
            _myPHTV_UpdateChannel($hash);
        }
        # Ambilight auch im Standby abfragen (Lounge Light laeuft weiter)
        _myPHTV_UpdateAmbilight($hash);
    }

    InternalTimer(gettimeofday() + $interval, 'myPHTV_Poll', $hash, 0);
    return undef;
}

sub _myPHTV_UpdateVolume {
    my ($hash) = @_;
    my ($err, $data) = myPHTV_Request($hash, 'GET', 'audio/volume');
    return if $err;

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'volume', $data->{current} // 0);
    readingsBulkUpdate($hash, 'mute',   ($data->{muted}  ? 'on' : 'off'));
    readingsEndUpdate($hash, 1);
}

sub _myPHTV_UpdateChannel {
    my ($hash) = @_;
    my ($err, $data) = myPHTV_Request($hash, 'GET', 'activities/tv');
    # Leere Antwort = kein TV-Kanal aktiv (z.B. HDMI-Quelle) – kein Fehler
    return if $err;
    return unless $data && ref($data) eq 'HASH' && %$data;

    my $ch = $data->{channel} // {};
    return unless %$ch;  # leeres channel-Objekt = HDMI oder App aktiv

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'channel',   $ch->{name}   // 'unknown');
    readingsBulkUpdate($hash, 'channelNr', $ch->{preset} // 0);
    readingsBulkUpdate($hash, 'channelId', $ch->{ccid}   // 0);
    readingsEndUpdate($hash, 1);
}

##############################################################
# Set
##############################################################

sub myPHTV_Set {
    my ($hash, $name, $cmd, @args) = @_;

    my $keyList   = join(',', sort keys %PHTV_KEYS);
    my $isPaired  = AttrVal($name, 'secret_username', '') ne '';
    my $inPairing = $hash->{helper}{pairTimestamp} ? 1 : 0;

    # channel-Dropdown dynamisch aus gecachter Kanalliste
    my $chDropdown = 'channel';
    my $chmap = $hash->{helper}{channels} // {};
    if (%$chmap) {
        my @chSorted = sort { ($chmap->{$a}{preset}+0) <=> ($chmap->{$b}{preset}+0) }
                       keys %$chmap;
        my $opts = join(',', map { $chmap->{$_}{name} } @chSorted);
        $chDropdown = "channel:$opts" if $opts;
    }

    # Dropdown-Liste für FHEMWEB
    my $setList =
        "on:noArg off:noArg toggle:noArg " .
        "volume:slider,0,1,100 volumeUp:noArg volumeDown:noArg " .
        "mute:on,off,toggle " .
        "$chDropdown channelUp:noArg channelDown:noArg " .
        "hdmi:1,2,3,4 " .
        "ambilightPower:on,off " .
        "ambilightMode:FOLLOW_VIDEO,FOLLOW_AUDIO,FOLLOW_COLOR,LOUNGE,OFF " .
        "ambilightStyle " .
        "ambilightColor " .
        "key:$keyList " .
        "pair:noArg";
    $setList .= " pairPin" if $inPairing;

    return "Unknown argument $cmd, choose one of $setList" if $cmd eq '?';

    # --- Power ---
    if ($cmd eq 'on') {
        my $mac = AttrVal($name, 'macaddr', $hash->{MAC} // '');
        _myPHTV_WOL($hash, $mac) if $mac;

        InternalTimer(gettimeofday() + 2, sub {
            myPHTV_Request($hash, 'POST', 'powerstate', {powerstate => 'On'});
        }, $hash, 0);
        readingsSingleUpdate($hash, 'state', 'on', 1);
        return undef;
    }

    if ($cmd eq 'off') {
        myPHTV_Request($hash, 'POST', 'powerstate', {powerstate => 'Standby'});
        readingsSingleUpdate($hash, 'state', 'off', 1);
        return undef;
    }

    if ($cmd eq 'toggle') {
        my $state = ReadingsVal($name, 'state', 'off');
        return myPHTV_Set($hash, $name, ($state eq 'on' ? 'off' : 'on'));
    }

    # --- Lautstärke ---
    if ($cmd eq 'volume') {
        return "Usage: set $name volume <0-100>" unless @args;
        my $vol = int($args[0]);
        $vol = 0   if $vol < 0;
        $vol = 100 if $vol > 100;
        my (undef, $cur) = myPHTV_Request($hash, 'GET', 'audio/volume');
        my $muted = ($cur && $cur->{muted}) ? JSON::true : JSON::false;
        myPHTV_Request($hash, 'POST', 'audio/volume',
            {current => $vol, muted => $muted});
        readingsSingleUpdate($hash, 'volume', $vol, 1);
        return undef;
    }

    if ($cmd eq 'volumeUp')   { _myPHTV_SendKey($hash, 'VolumeUp');   return undef; }
    if ($cmd eq 'volumeDown') { _myPHTV_SendKey($hash, 'VolumeDown'); return undef; }

    # --- Mute ---
    if ($cmd eq 'mute') {
        my $val = $args[0] // 'toggle';
        my $cur = ReadingsVal($name, 'mute', 'off');
        my $muted;
        if    ($val eq 'toggle') { $muted = ($cur eq 'on') ? 0 : 1; }
        elsif ($val eq 'on')     { $muted = 1; }
        else                     { $muted = 0; }
        my $vol = ReadingsVal($name, 'volume', 0);
        myPHTV_Request($hash, 'POST', 'audio/volume',
            {current => int($vol), muted => ($muted ? JSON::true : JSON::false)});
        readingsSingleUpdate($hash, 'mute', $muted ? 'on' : 'off', 1);
        return undef;
    }

    # --- Kanal ---
    if ($cmd eq 'channel') {
        return "Usage: set $name channel <name_oder_preset>" unless @args;
        return _myPHTV_SetChannel($hash, join(' ', @args));
    }

    if ($cmd eq 'channelUp')   { _myPHTV_SendKey($hash, 'ChannelStepUp');   return undef; }
    if ($cmd eq 'channelDown') { _myPHTV_SendKey($hash, 'ChannelStepDown'); return undef; }

    # --- HDMI Input (via Google Assistant Intent) ---
    if ($cmd eq 'hdmi') {
        return "Usage: set $name hdmi <1|2|3|4>" unless @args;
        my $n = int($args[0]);
        return "hdmi: Wert muss 1-4 sein" unless $n >= 1 && $n <= 4;
        return _myPHTV_SetHDMI($hash, $n);
    }

    # --- Fernbedienungstaste ---
    if ($cmd eq 'key') {
        return "Usage: set $name key <keyname>" unless @args;
        my $apiKey = $PHTV_KEYS{$args[0]} // $args[0];
        _myPHTV_SendKey($hash, $apiKey);
        return undef;
    }

    # --- Ambilight ---
    if ($cmd eq 'ambilightPower') {
        return "Usage: set $name ambilightPower on|off" unless @args;
        return _myPHTV_AmbilightPower($hash, lc($args[0]));
    }

    if ($cmd eq 'ambilightMode') {
        return "Usage: set $name ambilightMode <MODUS> [<STYLE>]" unless @args;
        return _myPHTV_AmbilightMode($hash, uc($args[0]), $args[1] ? uc($args[1]) : undef);
    }

    if ($cmd eq 'ambilightStyle') {
        # Shortcut: setzt FOLLOW_VIDEO mit gegebenem Style
        return "Usage: set $name ambilightStyle STANDARD|NATURAL|VIVID|GAME|COMFORT|RELAX" unless @args;
        return _myPHTV_AmbilightMode($hash, 'FOLLOW_VIDEO', uc($args[0]));
    }

    if ($cmd eq 'ambilightColor') {
        # Format: R,G,B (0-255) oder #RRGGBB
        return "Usage: set $name ambilightColor R,G,B oder #RRGGBB" unless @args;
        my ($r, $g, $b);
        if ($args[0] =~ /^#?([0-9a-fA-F]{2})([0-9a-fA-F]{2})([0-9a-fA-F]{2})$/) {
            ($r, $g, $b) = (hex($1), hex($2), hex($3));
        } elsif ($args[0] =~ /^(\d+),(\d+),(\d+)$/) {
            ($r, $g, $b) = ($1+0, $2+0, $3+0);
        } else {
            return "Format: R,G,B oder #RRGGBB";
        }
        return _myPHTV_AmbilightColor($hash, $r, $g, $b);
    }

    # --- Pairing ---
    if ($cmd eq 'pair') {
        return _myPHTV_PairRequest($hash);
    }

    if ($cmd eq 'pairPin') {
        return "Usage: set $name pairPin <pin>" unless @args;
        return _myPHTV_PairGrant($hash, $args[0]);
    }

    # Debug: rohe API-Antwort anzeigen (für Fehleranalyse)
    if ($cmd eq 'pairDebug') {
        my $ep = $args[0] // 'pair/request';
        my ($err, $data) = myPHTV_Request($hash, 'GET', $ep, undef, 1);
        return $err ? "Fehler: $err" : encode_json($data);
    }

    return "Unknown argument $cmd, choose one of $setList";
}

##############################################################
# Get
##############################################################

sub myPHTV_Get {
    my ($hash, $name, $cmd, @args) = @_;

    my $getList = 'channels:noArg info:noArg volume:noArg';
    return "Unknown argument $cmd, choose one of $getList" if $cmd eq '?';

    my $usage = "Unknown argument '$cmd'. Verfügbar: $getList";

    if ($cmd eq 'channels') {
        return _myPHTV_FetchChannels($hash);
    }

    if ($cmd eq 'info') {
        my ($err, $data) = myPHTV_Request($hash, 'GET', 'system');
        return "Fehler: $err" if $err;
        my $out = "=== Systeminformationen ===\n";
        foreach my $k (sort keys %$data) {
            next if ref($data->{$k});
            $out .= sprintf("%-25s %s\n", $k . ':', $data->{$k});
        }
        return $out;
    }

    if ($cmd eq 'volume') {
        _myPHTV_UpdateVolume($hash);
        return sprintf("volume=%s  mute=%s",
            ReadingsVal($name, 'volume', 0),
            ReadingsVal($name, 'mute',   'off'));
    }

    return $usage;
}

##############################################################
# Kanal setzen / Kanalliste laden
##############################################################

sub _myPHTV_SetChannel {
    my ($hash, $ch) = @_;
    my $name = $hash->{NAME};

    _myPHTV_FetchChannels($hash) unless %{$hash->{helper}{channels}};

    my $channels = $hash->{helper}{channels};
    my $ccid;
    my $found_ch;

    # Suche: erst exakter Namens-Match (case-insensitiv), dann Preset-Nummer
    foreach my $id (keys %$channels) {
        my $c = $channels->{$id};
        if (lc($c->{name} // '') eq lc($ch) ||
            ($c->{preset}  // '')  eq $ch) {
            $ccid     = $c->{ccid};
            $found_ch = $c;
            last;
        }
    }

    return "Kanal '$ch' nicht gefunden. Kanalliste mit: get $name channels" unless $ccid;

    my $list_version = $hash->{helper}{channelListVersion} // '4';

    my ($err) = myPHTV_Request($hash, 'POST', 'activities/tv', {
        channel     => { ccid => int($ccid) },
        channelList => { id => 'all', version => "$list_version" },
    });
    return "Fehler beim Kanalwechsel: $err" if $err;

    # Reading sofort aktualisieren
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'channel',   $found_ch->{name}   // $ch);
    readingsBulkUpdate($hash, 'channelNr', $found_ch->{preset} // 0);
    readingsBulkUpdate($hash, 'channelId', $ccid);
    readingsEndUpdate($hash, 1);

    return undef;
}

sub _myPHTV_FetchChannels {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    # Schritt 1: channeldb/tv – version der "all"-Liste holen
    my ($err1, $db) = myPHTV_Request($hash, 'GET', 'channeldb/tv');
    if ($err1) {
        Log3($name, 2, "myPHTV $name: channeldb/tv Fehler: $err1");
        return "Fehler beim Laden der Kanaldatenbank: $err1";
    }

    # version für spätere POST-Requests merken
    my $list_version = '4';  # Fallback
    foreach my $l (@{$db->{channelLists} // []}) {
        if (($l->{id} // '') eq 'all') {
            $list_version = $l->{version} // '4';
            last;
        }
    }
    $hash->{helper}{channelListVersion} = $list_version;

    # Schritt 2: vollständige Kanalliste laden
    my ($err2, $data) = myPHTV_Request($hash, 'GET', 'channeldb/tv/channelLists/all');
    if ($err2) {
        Log3($name, 2, "myPHTV $name: channelLists/all Fehler: $err2");
        return "Fehler beim Laden der Kanalliste: $err2";
    }

    my %chmap;
    foreach my $ch (@{$data->{Channel} // []}) {
        # Nur TV-Kanäle (audio_video), keine reinen Radio-Sender
        next unless ($ch->{serviceType} // '') eq 'audio_video';
        $chmap{$ch->{ccid}} = $ch;
    }
    $hash->{helper}{channels} = \%chmap;

    # Preset numerisch sortieren (preset ist String wie "1", "10", "100")
    my @sorted = sort { ($chmap{$a}{preset}+0) <=> ($chmap{$b}{preset}+0) }
                 keys %chmap;
    my $list = join(',', map { $chmap{$_}{name} } @sorted);

    Log3($name, 3, "myPHTV $name: " . scalar(keys %chmap) . " Kanäle geladen (v$list_version)");
    return scalar(keys %chmap) . " Kanäle geladen";
}

##############################################################
# HDMI Input via Google Assistant Intent
# Verifiziert auf 75PML9506/12 (MSAF_2019_P / API 6.1)
# Quelle: ioBroker.philips-tv main.js – hdmiInputGoogleAssistant
##############################################################

sub _myPHTV_SetHDMI {
    my ($hash, $n) = @_;
    my $name = $hash->{NAME};

    my ($err) = myPHTV_Request($hash, 'POST', 'activities/launch', {
        intent => {
            extras    => { query => "HDMI $n" },
            action    => 'Intent {  act=android.intent.action.ASSIST cmp=com.google.android.katniss/com.google.android.apps.tvsearch.app.launch.trampoline.SearchActivityTrampoline flg=0x10200000 }',
            component => {
                packageName => 'com.google.android.katniss',
                className   => 'com.google.android.apps.tvsearch.app.launch.trampoline.SearchActivityTrampoline',
            },
        },
    });

    if ($err) {
        Log3($name, 2, "myPHTV $name: HDMI $n Fehler: $err");
        return "HDMI $n fehlgeschlagen: $err";
    }

    readingsSingleUpdate($hash, 'hdmiInput', "HDMI $n", 1);
    Log3($name, 4, "myPHTV $name: HDMI $n gesetzt");
    return undef;
}

##############################################################
# Taste senden
##############################################################

sub _myPHTV_SendKey {
    my ($hash, $key) = @_;
    myPHTV_Request($hash, 'POST', 'input/key', {key => $key});
}

##############################################################
# Pairing
##############################################################

sub _myPHTV_PairRequest {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    # device_id generieren falls nicht vorhanden
    # Exakt wie Python: ''.join(random.choice(ascii_uppercase+digits+ascii_lowercase) for _ in range(16))
    my $device_id = AttrVal($name, 'secret_device_id', '');
    unless ($device_id) {
        my @chars = ('a'..'z','A'..'Z','0'..'9');
        $device_id = join '', map { $chars[int(rand(scalar @chars))] } 1..16;
        CommandAttr(undef, "$name secret_device_id $device_id");
    }
    $hash->{helper}{pairDeviceId} = $device_id;

    my ($err, $data) = myPHTV_Request($hash, 'POST', 'pair/request', {
        device => {
            id          => $device_id,
            device_name => 'FHEM',
            device_os   => 'Android',
            app_id      => 'fhem',
            app_name    => 'FHEM',
            type        => 'native',
        },
        scope => ['read', 'write', 'control'],
    }, 0);  # kein Auth für pair/request

    return "Pair-Anfrage fehlgeschlagen: $err" if $err;

    Log3($name, 3, "myPHTV $name: pair/request Response: " . encode_json($data));

    $hash->{helper}{pairTimestamp} = $data->{timestamp} // '';
    $hash->{helper}{pairAuthKey}   = $data->{auth_key}  // '';

    Log3($name, 3, "myPHTV $name: Pairing initiiert (timestamp=$data->{timestamp})");
    return "Pairing gestartet. PIN auf dem TV eingeben mit: set $name pairPin <pin>";
}

sub _myPHTV_PairGrant {
    my ($hash, $pin) = @_;
    my $name = $hash->{NAME};

    my $timestamp = $hash->{helper}{pairTimestamp};
    my $auth_key  = $hash->{helper}{pairAuthKey};   # kann leer sein
    # device_id: erst aus helper (direkt nach pair gesetzt), dann aus Attribut
    my $device_id = $hash->{helper}{pairDeviceId} // AttrVal($name, 'secret_device_id', '');

    Log3($name, 3, "myPHTV $name: PairGrant called - pin=$pin " .
        "timestamp='" . ($timestamp//'') . "' " .
        "device_id='" . ($device_id//'') . "' " .
        "auth_key='"  . ($auth_key  ? substr($auth_key,0,8).'...' : '') . "'");

    # Nur timestamp und device_id sind zwingend erforderlich
    unless ($timestamp && $device_id) {
        Log3($name, 2, "myPHTV $name: PairGrant Guard greift - " .
            "timestamp=" . ($timestamp ? 'OK' : 'LEER') . " " .
            "device_id=" . ($device_id ? 'OK' : 'LEER'));
        return "Kein aktives Pairing. Zuerst: set $name pair";
    }

    $pin =~ s/^\s+|\s+$//g;  # trim – FHEM kann Whitespace anhängen

    # Exakt wie Python suborb/philips_android_tv create_signature():
    # sign = HMAC.new(secret_key, to_sign, SHA)
    # return b64encode(sign.hexdigest().encode())
    my $raw_hmac = hmac_sha1($timestamp . $pin, $PHTV_SECRET);
    my $hex_sig  = unpack('H*', $raw_hmac);    # .hexdigest() Äquivalent
    my $sig_b64  = encode_base64($hex_sig, ''); # b64encode(hex_str.encode())

    Log3($name, 3, "myPHTV $name: PairGrant - device_id=$device_id " .
        "timestamp=$timestamp pin='$pin' " .
        "sig=$sig_b64 auth_key=" .
        ($auth_key ? substr($auth_key,0,8).'...' : '(leer)'));

    my ($err, $data) = myPHTV_Request($hash, 'POST', 'pair/grant', {
        device => {
            id          => $device_id,
            device_name => 'FHEM',
            device_os   => 'Android',
            app_id      => 'fhem',
            app_name    => 'FHEM',
            type        => 'native',
        },
        auth => {
            auth_AppId     => '1',
            pin            => "$pin",          # String, wie Python-Referenz: str(pin)
            auth_timestamp => int($timestamp),  # Integer, wie Python-Referenz
            auth_signature => $sig_b64,
        },
    }, 1,          # Digest Auth mit device_id:auth_key
       $device_id, $auth_key);

    return "Pairing fehlgeschlagen: $err" if $err;

    Log3($name, 3, "myPHTV $name: pair/grant Response: " . encode_json($data));

    # Nach erfolgreichem pair/grant:
    # username = device_id, password = auth_key (aus pair/request)
    # Manche Firmwares liefern in der grant-Response nochmals andere Keys - bevorzuge die
    my $final_user = $data->{device_id} // $data->{username} // $device_id;
    my $final_pass = $data->{auth_key}  // $data->{password}  // $auth_key;

    CommandDeleteAttr(undef, "$name secret_username");
    CommandDeleteAttr(undef, "$name secret_password");
    CommandAttr(undef, "$name secret_username $final_user");
    CommandAttr(undef, "$name secret_password $final_pass") if $final_pass;

    $hash->{helper}{pairTimestamp} = '';
    $hash->{helper}{pairAuthKey}   = '';

    Log3($name, 3, "myPHTV $name: Pairing erfolgreich - user=$final_user");
    readingsSingleUpdate($hash, 'paired', 'yes', 1);
    return "Pairing erfolgreich. username=$final_user in Attributen gespeichert.";
}

##############################################################
# HTTP-Request (mit optionalem Digest Auth)
##############################################################

sub myPHTV_Request {
    my ($hash, $method, $endpoint, $body, $use_auth, $user, $pass) = @_;
    my $name = $hash->{NAME};

    $use_auth //= 1;
    my $api = AttrVal($name, 'apiVersion', 6) + 0;
    my $ip  = $hash->{IP};

    my ($scheme, $port);
    if ($api == 5) {
        $scheme   = 'http';
        $port     = 1925;
        $use_auth = 0;
    } else {
        $scheme = 'https';
        $port   = 1926;
    }

    my $url       = "$scheme://$ip:$port/$api/$endpoint";
    my $json_body = ($method ne 'GET') ? ($body ? encode_json($body) : '{}') : '';

    if ($use_auth) {
        $user //= AttrVal($name, 'secret_username', '');
        $pass //= AttrVal($name, 'secret_password', '');
    }

    my $ua = LWP::UserAgent->new(
        timeout  => 5,
        ssl_opts => { verify_hostname => 0, SSL_verify_mode => 0 },
    );

    # Body immer senden – TV erwartet Content beim ersten Request
    my $make_req = sub {
        my ($auth_hdr) = @_;
        my $r = HTTP::Request->new($method => $url);
        if ($method ne 'GET') {
            $r->header('Content-Type' => 'application/json');
            $r->content($json_body);
        }
        $r->header('Authorization' => $auth_hdr) if $auth_hdr;
        return $r;
    };

    # Erster Versuch – TV antwortet mit 401 + WWW-Authenticate
    my $resp = $ua->request($make_req->());

    if ($resp->code == 401 && $use_auth && $user && $pass) {
        my $www_auth = $resp->header('WWW-Authenticate') // '';
        Log3($name, 3, "myPHTV $name: 401 challenge: $www_auth");

#       my %p;
#       while ($www_auth =~ /(\w+)="([^"]+)"/g) { $p{$1} = $2; }
#       while ($www_auth =~ /(\w+)=([^",\s]+)/g) { $p{$1} //= $2; }
#       my $realm  = $p{realm}  // '';
#       my $nonce  = $p{nonce}  // '';
#       my $qop    = $p{qop}    // '';
#       my $opaque = $p{opaque} // '';
#       my $uri = $url;
#       $uri =~ s|^https?://[^/]+||;
#       my $ha1      = md5_hex("$user:$realm:$pass");
#       my $ha2      = md5_hex("$method:$uri");
#       my $nc       = '00000001';
#       my $cnonce   = sprintf('%08x', int(rand(0xFFFFFFFF)));
#       my $response = $qop =~ /auth/
#           ? md5_hex("$ha1:$nonce:$nc:$cnonce:auth:$ha2")
#           : md5_hex("$ha1:$nonce:$ha2");
#       my $auth_hdr = sprintf(
#           'Digest username="%s", realm="%s", nonce="%s", uri="%s", response="%s"',
#           $user, $realm, $nonce, $uri, $response);
#       $auth_hdr .= qq(, qop=auth, nc=$nc, cnonce="$cnonce") if $qop =~ /auth/;
#       $auth_hdr .= qq(, opaque="$opaque")                   if $opaque;
#       Log3($name, 3, "myPHTV $name: Digest ha1=$ha1 ha2=$ha2 resp=$response");

        my $auth_hdr = _myPHTV_BuildDigestHeader(
            $www_auth, $method, $url, $user, $pass, 0);  # pre_hashed=0

        Log3($name, 3, "myPHTV $name: Digest-Header: $auth_hdr");
        Log3($name, 3, "myPHTV $name: body=" . $json_body);

        $resp = $ua->request($make_req->($auth_hdr));
        Log3($name, 3, "myPHTV $name: Digest-Retry -> " . $resp->code);
    }

    unless ($resp->is_success) {
        Log3($name, 3, "myPHTV $name: FEHLER $method $endpoint -> " .
            $resp->code . " " . $resp->message);
        return ("HTTP " . $resp->code . ": " . $resp->message, undef);
    }

    my $content = $resp->decoded_content // '';
    return (undef, {}) unless length($content) > 2;

    my $data;
    eval { $data = decode_json($content) };
    return ("JSON parse error: $@", undef) if $@;

    return (undef, $data);
}

##############################################################
# Digest Auth - Header berechnen (ohne HTTP::Request::clone)
##############################################################

sub _myPHTV_BuildDigestHeader {
    my ($www_auth, $method, $url, $user, $pass, $pre_hashed) = @_;
    return undef unless $www_auth =~ /Digest/i;

    # Challenge-Parameter extrahieren
    my %p;
    while ($www_auth =~ /(\w+)="([^"]+)"/g) { $p{$1} = $2; }
    while ($www_auth =~ /(\w+)=([^",\s]+)/g) { $p{$1} //= $2; }

    my $realm  = $p{realm}  // '';
    my $nonce  = $p{nonce}  // '';
    my $qop    = $p{qop}    // '';
    my $opaque = $p{opaque} // '';

    # URI-Pfad aus vollständiger URL extrahieren
    my $uri = $url;
    $uri =~ s|^https?://[^/]+||;
    $uri ||= '/';

    # HA1: bei pair/grant ist auth_key bereits der pre-hashed HA1
    # bei normalen Requests: md5(user:realm:pass)
    my $ha1 = $pre_hashed ? $pass : md5_hex("$user:$realm:$pass");
    my $ha2 = md5_hex("$method:$uri");

    my $nc     = '00000001';
    my $cnonce = sprintf('%08x', int(rand(0xFFFFFFFF)));

    my $response;
    if ($qop =~ /auth/) {
        $response = md5_hex("$ha1:$nonce:$nc:$cnonce:auth:$ha2");
    } else {
        $response = md5_hex("$ha1:$nonce:$ha2");
    }

    my $auth_header = sprintf(
        'Digest username="%s", realm="%s", nonce="%s", uri="%s", response="%s"',
        $user, $realm, $nonce, $uri, $response
    );
    $auth_header .= ", qop=auth, nc=$nc, cnonce=\"$cnonce\"" if $qop =~ /auth/;
    $auth_header .= ", opaque=\"$opaque\""                   if $opaque;

    return $auth_header;
}

##############################################################
# Wake-on-LAN
##############################################################

sub _myPHTV_WOL {
    my ($hash, $mac) = @_;
    my $name = $hash->{NAME};

    $mac =~ s/[:\-\.\s]//g;
    unless (length($mac) == 12) {
        Log3($name, 2, "myPHTV $name: Ungültige MAC: $mac");
        return;
    }

    my $broadcast = AttrVal($name, 'wol_broadcast', '255.255.255.255');
    my $packet    = pack('C6', (0xFF) x 6) . (pack('H12', $mac) x 16);

    my $sock = IO::Socket::INET->new(
        Proto     => 'udp',
        PeerAddr  => $broadcast,
        PeerPort  => 9,
        Broadcast => 1,
    );

    if ($sock) {
        $sock->send($packet);
        $sock->close();
        Log3($name, 4, "myPHTV $name: WOL-Paket gesendet an $mac (Broadcast: $broadcast)");
    } else {
        Log3($name, 2, "myPHTV $name: WOL-Socket Fehler: $!");
    }
}

##############################################################
# Ambilight
# Verifiziert auf 75PML9506/12 (API 6.1)
# Endpoints: ambilight/power, ambilight/currentconfiguration,
#            ambilight/cached, ambilight/lounge
##############################################################

sub _myPHTV_AmbilightPower {
    my ($hash, $val) = @_;
    my $name = $hash->{NAME};
    my $ps = ($val eq 'on') ? 'On' : 'Off';
    my ($err) = myPHTV_Request($hash, 'POST', 'ambilight/power', {power => $ps});
    return "ambilight power Fehler: $err" if $err;
    readingsSingleUpdate($hash, 'ambilight_power', lc($ps), 1);
    return undef;
}

sub _myPHTV_AmbilightMode {
    my ($hash, $mode, $algo) = @_;
    my $name = $hash->{NAME};

    my $body;
    if ($mode eq 'OFF') {
        $body = { styleName => 'OFF', isExpert => JSON::false };
    }
    elsif ($mode eq 'FOLLOW_VIDEO') {
        $algo //= 'VIVID';
        $body = { styleName => 'FOLLOW_VIDEO', isExpert => JSON::false, menuSetting => uc($algo) };
    }
    elsif ($mode eq 'FOLLOW_AUDIO') {
        $algo //= 'ENERGY_ADAPTIVE_BRIGHTNESS';
        $body = { styleName => 'FOLLOW_AUDIO', isExpert => JSON::false, algorithm => uc($algo), tuning => 0 };
    }
    elsif ($mode eq 'FOLLOW_COLOR') {
        $algo //= 'MANUAL_HUE';
        $body = { styleName => 'FOLLOW_COLOR', isExpert => JSON::false, algorithm => uc($algo), speed => 128 };
    }
    elsif ($mode eq 'LOUNGE') {
        $body = { styleName => 'LOUNGE', isExpert => JSON::false };
    }
    else {
        return "Unbekannter Ambilight-Modus: $mode";
    }

    my ($err) = myPHTV_Request($hash, 'POST', 'ambilight/currentconfiguration', $body);
    return "ambilight mode Fehler: $err" if $err;

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'ambilight_mode',  $mode);
    readingsBulkUpdate($hash, 'ambilight_style', $algo // '');
    readingsEndUpdate($hash, 1);
    return undef;
}

sub _myPHTV_AmbilightColor {
    my ($hash, $r, $g, $b) = @_;
    my $name = $hash->{NAME};

    myPHTV_Request($hash, 'POST', 'ambilight/currentconfiguration',
        { styleName => 'MANUAL', isExpert => JSON::false });

    # Alle Segmente auf RGB setzen (left 0-5, top 0-10, right 0-5, bottom 0-9)
    my $pixel = { r => int($r), g => int($g), b => int($b) };
    my %layer1 = (
        left   => { map { $_ => $pixel } 0..5  },
        top    => { map { $_ => $pixel } 0..10 },
        right  => { map { $_ => $pixel } 0..5  },
        bottom => { map { $_ => $pixel } 0..9  },
    );

    my ($err) = myPHTV_Request($hash, 'POST', 'ambilight/cached', { layer1 => \%layer1 });
    return "ambilight color Fehler: $err" if $err;

    my $hex = sprintf('#%02x%02x%02x', $r, $g, $b);
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'ambilight_mode',  'MANUAL');
    readingsBulkUpdate($hash, 'ambilight_color', $hex);
    readingsEndUpdate($hash, 1);
    return undef;
}

sub _myPHTV_UpdateAmbilight {
    my ($hash) = @_;

    my ($err1, $pwr) = myPHTV_Request($hash, 'GET', 'ambilight/power');
    return if $err1;

    my ($err2, $cfg) = myPHTV_Request($hash, 'GET', 'ambilight/currentconfiguration');
    return if $err2;

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, 'ambilight_power', lc($pwr->{power} // 'off'));
    readingsBulkUpdate($hash, 'ambilight_mode',  $cfg->{styleName} // 'unknown');
    readingsBulkUpdate($hash, 'ambilight_style', $cfg->{menuSetting} // $cfg->{algorithm} // '');
    readingsEndUpdate($hash, 1);
}

##############################################################
# HMAC-SHA1 (ohne externe Module)
##############################################################

sub _myPHTV_HMAC_SHA1 {
    my ($key, $data) = @_;
    my $block = 64;

    $key = sha1($key) if length($key) > $block;
    $key .= "\x00" x ($block - length($key));

    my $ipad = $key ^ ("\x36" x $block);
    my $opad = $key ^ ("\x5c" x $block);

    return sha1($opad . sha1($ipad . $data));
}

##############################################################
##############################################################

sub myPHTV_FW_detailFn {
    my ($FW_wname, $name, $room, $pageHash) = @_;
    return '' if IsDisabled($name);

    my $state = ReadingsVal($name, 'state', 'off');
    my $mute  = ReadingsVal($name, 'mute',  'off');

    my $base = "$FW_ME?cmd=set%20$name";
    $room //= '';
    my $r = $room ? "&room=" . urlEncode($room) : '';

    my $C_BG     = '#1a1a1a';
    my $C_BTN    = '#333';
    my $C_RED    = '#c0392b';
    my $C_TEXT   = '#e0e0e0';
    my $C_ACCENT = '#2980b9';
    my $C_GREEN  = '#27ae60';

    my $bs = sub {
        my ($bg, $fg, $w) = @_;
        $bg //= $C_BTN; $fg //= $C_TEXT; $w //= '44px';
        return "display:inline-block;padding:7px 4px;margin:1px;background:$bg;" .
               "color:$fg;border-radius:4px;text-decoration:none;cursor:pointer;" .
               "font-size:0.95em;border:1px solid #555;font-family:sans-serif;" .
               "width:$w;text-align:center;box-sizing:border-box;";
    };

    my $btn = sub {
        my ($label, $set, $title, $bg, $fg, $w) = @_;
        return sprintf('<a href="%s%%20%s%s" title="%s" style="%s">%s</a>',
            $base, $set, $r, ($title//''), $bs->($bg,$fg,$w), $label);
    };

    my $row = sub {
        my ($inner) = @_;
        return "<div style=\"display:flex;align-items:center;justify-content:center;" .
               "gap:3px;margin:2px 0\">$inner</div>\n";
    };

    my $sep = "<div style=\"height:6px\"></div>\n";

    my $mute_bg = ($mute  eq 'on') ? $C_RED   : $C_BTN;
    my $on_bg   = ($state eq 'on') ? $C_GREEN  : $C_BTN;
    my $off_bg  = ($state ne 'on') ? $C_RED    : $C_BTN;

    my $left =
        $row->( $btn->('ON',  'on',  'Einschalten', $on_bg,  '#fff', '92px') .
                $btn->('OFF', 'off', 'Standby',     $off_bg, '#fff', '92px') ) .
        $sep .
        $row->( $btn->('&#9776;', 'key%20PhilipsMenu', 'Kurzmenü') .
                $btn->('<span style="font-size:1.3em">&#8962;</span>', 'key%20Home', 'Home') .
                $btn->('&#9783;', 'key%20Source', 'Quellen') ) .
        $sep .
        $row->( $btn->('&#9650;', 'key%20CursorUp',    'Hoch') ) .
        $row->( $btn->('&#9664;', 'key%20CursorLeft',  'Links') .
                $btn->('&#9711;', 'key%20Confirm',     'OK', $C_ACCENT) .
                $btn->('&#9654;', 'key%20CursorRight', 'Rechts') ) .
        $row->( $btn->('&#9660;', 'key%20CursorDown',  'Runter') ) .
        $sep .
        $row->( $btn->('&#8592;', 'key%20Back', 'Zurueck') .
                $btn->('<span style="font-size:1.3em">&#8962;</span>', 'key%20Home', 'Home') .
                $btn->('&#9783;', 'key%20TvGuide', 'TV Guide') ) .
        $sep .
        $row->( $btn->('&#9664;&#9664;', 'key%20Rewind',      'Zurueckspulen') .
                $btn->('&#9654;',        'key%20Play',        'Play') .
                $btn->('&#9654;&#9654;', 'key%20FastForward', 'Vorspulen') ) .
        $row->( $btn->('&#9632;',        'key%20Stop',        'Stop') .
                $btn->('&#9646;&#9646;', 'key%20Pause',       'Pause') .
                $btn->('&#9679;',        'key%20Record',      'Aufnahme', $C_RED) );

    my $spacer = "<div style=\"width:44px;height:1px\"></div>";

    my $right =
        $row->( $btn->('&nbsp;', 'key%20RedColour',    'Rot',  '#c0392b', undef, '38px') .
                $btn->('&nbsp;', 'key%20GreenColour',  'Gruen','#27ae60', undef, '38px') .
                $btn->('&nbsp;', 'key%20YellowColour', 'Gelb', '#f39c12', undef, '38px') .
                $btn->('&nbsp;', 'key%20BlueColour',   'Blau', '#2980b9', undef, '38px') ) .
        $sep .
        $row->( $btn->('+', 'volumeUp',   'Lauter',  undef, undef, '44px') .
                $btn->('TV', 'key%20WatchTV', 'TV', undef, undef, '44px') .
                $btn->('+', 'channelUp',  'Kanal +', undef, undef, '44px') ) .
        $row->( $btn->('-', 'volumeDown', 'Leiser',  undef, undef, '44px') .
                $btn->('&#128263;', 'mute%20toggle', 'Mute', $mute_bg, undef, '44px') .
                $btn->('-', 'channelDown','Kanal -', undef, undef, '44px') ) .
        $sep .
        $row->( $btn->('1', 'key%20Digit1', '1') .
                $btn->('2', 'key%20Digit2', '2') .
                $btn->('3', 'key%20Digit3', '3') ) .
        $row->( $btn->('4', 'key%20Digit4', '4') .
                $btn->('5', 'key%20Digit5', '5') .
                $btn->('6', 'key%20Digit6', '6') ) .
        $row->( $btn->('7', 'key%20Digit7', '7') .
                $btn->('8', 'key%20Digit8', '8') .
                $btn->('9', 'key%20Digit9', '9') ) .
        $row->( $btn->('TEXT', 'key%20Teletext', 'Teletext') .
                $btn->('0',   'key%20Digit0',   '0') .
                $btn->('INFO', 'key%20Info', 'Info') );

    my $html =
        "<div style=\"display:inline-flex;gap:14px;align-items:flex-start;" .
        "background:$C_BG;border-radius:12px;padding:14px 12px;" .
        "box-shadow:0 2px 8px rgba(0,0,0,0.5);margin:8px 0\">\n" .
        "<div>$left</div>\n" .
        "<div style=\"width:1px;background:#444;align-self:stretch\"></div>\n" .
        "<div>$right</div>\n" .
        "</div>\n";

    return $html;
}

##############################################################
# POD-Dokumentation
##############################################################

1;

=pod
=item device
=item summary Philips Smart TV Steuerung (Android TV API & JointSpace)
=item summary_DE Philips Smart TV Steuerung über JointSpace/Android TV API

=begin html

<a name="myPHTV"></a>
<h3>myPHTV</h3>
<ul>
  Steuert Philips Smart TVs über die JointSpace-API (v5, HTTP) und die
  Android-TV-API (v6, HTTPS). Für Android-TVs (Baujahr ~2016+) ist ein
  einmaliger Pairing-Vorgang erforderlich.<br><br>

  Erforderliche Perl-Module: <code>LWP::UserAgent</code>,
  <code>LWP::Protocol::https</code>, <code>JSON</code>, <code>IO::Socket::INET</code>,
  <code>Digest::MD5</code>, <code>Digest::SHA</code>, <code>MIME::Base64</code>
  <br><br>

  <a name="myPHTV_Define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; myPHTV &lt;ip&gt; [&lt;mac&gt;]</code><br><br>
    Die MAC-Adresse ist optional und wird für Wake-on-LAN benötigt.
    Sie kann alternativ über das Attribut <code>macaddr</code> gesetzt werden.<br><br>
    <b>Beispiel:</b><br>
    <code>define PhilipsTV myPHTV 192.168.1.100 AA:BB:CC:DD:EE:FF</code>
  </ul>
  <br>

  <a name="myPHTV_Pairing"></a>
  <b>Pairing (Android TV, API v6)</b>
  <ul>
    Nur einmalig erforderlich. Die generierten Credentials werden automatisch
    als Attribute gespeichert.<br><br>
    <code>set &lt;name&gt; pair</code> → PIN erscheint auf dem TV-Bildschirm<br>
    <code>set &lt;name&gt; pairPin &lt;pin&gt;</code> → Pairing abschließen
  </ul>
  <br>

  <a name="myPHTV_Set"></a>
  <b>Set-Befehle</b>
  <ul>
    <li><b>on</b> – Einschalten (WOL + API)</li>
    <li><b>off</b> – Standby</li>
    <li><b>toggle</b> – Ein/Aus wechseln</li>
    <li><b>volume &lt;0-100&gt;</b> – Lautstärke setzen</li>
    <li><b>volumeUp / volumeDown</b> – Lautstärke schrittweise</li>
    <li><b>mute on|off|toggle</b> – Stummschalten</li>
    <li><b>channel &lt;name_oder_preset&gt;</b> – Kanal wechseln</li>
    <li><b>channelUp / channelDown</b> – Kanal schrittweise</li>
    <li><b>key &lt;keyname&gt;</b> – Fernbedienungstaste senden (z.B. Home, Back, ok ...)</li>
    <li><b>get channels</b> – Kanalliste laden (wird intern gecacht)</li>
    <li><b>pair</b> – Pairing initiieren</li>
    <li><b>pairPin &lt;pin&gt;</b> – PIN bestätigen</li>
  </ul>
  <br>

  <a name="myPHTV_Get"></a>
  <b>Get-Befehle</b>
  <ul>
    <li><b>channels</b> – Kanalliste neu laden und anzeigen</li>
    <li><b>info</b> – Systeminformationen des TVs</li>
    <li><b>volume</b> – Aktuelle Lautstärke und Mute-Status</li>
  </ul>
  <br>

  <a name="myPHTV_Readings"></a>
  <b>Readings</b>
  <ul>
    <li><b>state</b> – on / off / absent / disabled</li>
    <li><b>presence</b> – present / absent</li>
    <li><b>powerstate</b> – Rohwert der TV-API (On / Standby)</li>
    <li><b>volume</b> – Lautstärke 0–100</li>
    <li><b>mute</b> – on / off</li>
    <li><b>channel</b> – Name des aktuellen Senders</li>
    <li><b>channelNr</b> – Preset-Nummer des Senders</li>
    <li><b>channelId</b> – Interne CCID</li>
    <li><b>paired</b> – yes (nach erfolgreichem Pairing)</li>
  </ul>
  <br>

  <a name="myPHTV_Attr"></a>
  <b>Attribute</b>
  <ul>
    <li><b>pollingInterval</b> – Abfrageintervall in Sekunden (Default: 10)</li>
    <li><b>macaddr</b> – MAC-Adresse für Wake-on-LAN (Format: AA:BB:CC:DD:EE:FF)</li>
    <li><b>wol_broadcast</b> – Broadcast-IP für WOL (Default: 255.255.255.255)</li>
    <li><b>apiVersion</b> – 5 (ältere TVs, HTTP) oder 6 (Android TV, HTTPS, Default: 6)</li>
    <li><b>secret_device_id</b> – Automatisch beim Pairing gesetzt</li>
    <li><b>secret_username</b> – Automatisch beim Pairing gesetzt</li>
    <li><b>secret_password</b> – Automatisch beim Pairing gesetzt</li>
    <li><b>disable</b> – Modul deaktivieren (1/0)</li>
  </ul>
</ul>

=end html

=cut
