##############################################################################
# 99_myAlexaShopping.pm
#
# Autor:   tompsg
# API:     Alexa Shopping List V2 (inoffiziell)
#
# Define:  define <name> myAlexaShopping [Listenname]
#
# Attribute:
#   amazon_url    - Amazon Domain (default: amazon.de)
#   cookie_file   - Pfad zur alexa_cookie.json
#   interval      - Polling-Intervall in Sekunden (default: 60)
#   disable       - 1 deaktiviert das Polling
#
# Readings:
#   state         - Kommaliste aktiver Items | error | updating | initialized
#   item_01..XX   - Einzelne Items
#   item_count    - Anzahl aktiver Items
#   last_update   - Letzter erfolgreicher Sync
#   last_error    - Letzter Fehler
#
# Set:
#   update              - Liste sofort neu laden
#   addItem <text>      - Item hinzufügen
#   deleteItem <text>   - Item per Name löschen (case-insensitiv)
#   deleteItemById <id> - Item per Alexa-ID löschen
#   deleteItemByNr      - Item per Dropdown löschen
#   clearList           - Alle Items löschen
#   reloadCookie        - Cookie neu einlesen
#
# Get:
#   list                - Lesbare Textliste
#   items               - JSON-Array
#   showLists           - Alle verfügbaren Alexa-Listen
##############################################################################

package main;

use strict;
use warnings;
use HttpUtils;
use JSON;
use Encode qw(encode_utf8);
use POSIX qw(strftime);


my %myAlexaShopping_sets = (
    "update"          => "",
    "addItem"         => "",
    "deleteItem"      => "",
    "deleteItemById"  => "",
    "deleteItemByNr"  => "",
    "clearList"       => "",
    "reloadCookie"    => "",
);

##############################################################################
sub myAlexaShopping_Initialize {
    my ($hash) = @_;
    $hash->{DefFn}    = "myAlexaShopping_Define";
    $hash->{UndefFn}  = "myAlexaShopping_Undef";
    $hash->{SetFn}    = "myAlexaShopping_Set";
    $hash->{GetFn}    = "myAlexaShopping_Get";
    $hash->{AttrFn}   = "myAlexaShopping_Attr";
    $hash->{AttrList} = "amazon_url cookie_file "
                      . "interval:10,30,60,120,300 "
                      . "disable:0,1 "
                      . $readingFnAttributes;
    return undef;
}

##############################################################################
sub myAlexaShopping_Define {
    my ($hash, $def) = @_;
    my @args = split /\s+/, $def;
    return "Usage: define <n> myAlexaShopping [Listenname]" if @args < 2;

    my $name = $args[0];
    $hash->{NAME}    = $name;
    $hash->{VERSION} = "1.1";

    # Optionaler Listenname im define: define myAlexa myAlexaShopping Einkaufsliste
    my $list_name = (@args >= 3) ? join(" ", @args[2..$#args]) : "Einkaufsliste";

    $hash->{helper}{amazon_url}  = "amazon.de";
    $hash->{helper}{list_name}   = $list_name;
    $hash->{LIST_NAME}           = $list_name;
    $hash->{helper}{cookie_file} = "/opt/fhem/alexa_cookie.json";
    $hash->{helper}{interval}    = 60;
    $hash->{helper}{cookie}      = "";
    $hash->{helper}{list_id}     = "";
    $hash->{helper}{items}       = [];
    $hash->{helper}{clear_queue} = [];

    readingsSingleUpdate($hash, "state", "initialized", 1);

    InternalTimer(gettimeofday() + 5, "myAlexaShopping_Timer", $hash, 0);

    Log3($name, 3, "myAlexaShopping ($name): defined");
    return undef;
}

##############################################################################
sub myAlexaShopping_Undef {
    my ($hash, $name) = @_;
    RemoveInternalTimer($hash);
    return undef;
}

##############################################################################
sub myAlexaShopping_Attr {
    my ($cmd, $name, $attr, $val) = @_;
    my $hash = $defs{$name};
    return undef unless $hash;

    if ($cmd eq "set") {
        if ($attr eq "amazon_url")      { $hash->{helper}{amazon_url}  = $val }
        if ($attr eq "cookie_file")     { $hash->{helper}{cookie_file} = $val;
                                          $hash->{helper}{cookie}      = "" }
        if ($attr eq "interval") {
            $hash->{helper}{interval} = $val;
            RemoveInternalTimer($hash);
            InternalTimer(gettimeofday() + $val, "myAlexaShopping_Timer", $hash, 0);
        }
    }
    return undef;
}

##############################################################################
sub myAlexaShopping_Set {
    my ($hash, $name, $cmd, @args) = @_;

    my $items = $hash->{helper}{items} // [];
    my @dropdown_nr;
    for my $idx (0 .. $#{$items}) {
        my $rname = sprintf("item_%02d", $idx + 1);
        my $label = $items->[$idx]{value};
        $label =~ s/,/./g;
        $label =~ s/\s+/_/g;
        push @dropdown_nr, "$rname:$label";
    }
    my $delete_nr = @dropdown_nr ? "deleteItemByNr:" . join(",", @dropdown_nr) : "deleteItemByNr";

    my $list = "update:noArg reloadCookie:noArg clearList:noArg addItem deleteItem deleteItemById $delete_nr";
    return "unknown argument $cmd, choose one of $list" unless exists $myAlexaShopping_sets{$cmd};

    if ($cmd eq "update") {
        RemoveInternalTimer($hash);
        $hash->{helper}{list_id} = "";
        myAlexaShopping_FetchListId($hash);
        my $interval = AttrVal($name, "interval", $hash->{helper}{interval});
        InternalTimer(gettimeofday() + $interval, "myAlexaShopping_Timer", $hash, 0);
        return undef;
    }

    if ($cmd eq "reloadCookie") {
        $hash->{helper}{cookie}  = "";
        $hash->{helper}{list_id} = "";
        myAlexaShopping_LoadCookie($hash);
        myAlexaShopping_FetchListId($hash) if $hash->{helper}{cookie};
        return undef;
    }

    if ($cmd eq "addItem") {
        return "Usage: set $name addItem <text>" unless @args;
        my $text = join(" ", @args);
        myAlexaShopping_AddItem($hash, $text);
        return undef;
    }

    if ($cmd eq "deleteItem") {
        return "Usage: set $name deleteItem <text>" unless @args;
        my $text = lc(join(" ", @args));
        my ($item) = grep { lc($_->{value}) eq $text } @{ $hash->{helper}{items} };
        return "Item '$text' nicht gefunden" unless $item;
        myAlexaShopping_DeleteItem($hash, $item->{id}, $item->{version});
        return undef;
    }

    if ($cmd eq "deleteItemById") {
        return "Usage: set $name deleteItemById <id>" unless @args;
        my ($item) = grep { $_->{id} eq $args[0] } @{ $hash->{helper}{items} };
        return "Item id '$args[0]' nicht gefunden" unless $item;
        myAlexaShopping_DeleteItem($hash, $item->{id}, $item->{version});
        return undef;
    }

    if ($cmd eq "deleteItemByNr") {
        return "Usage: set $name deleteItemByNr <item_XX:Label>" unless @args;
        my $arg = $args[0];
        my $label = "";
        if ($arg =~ /^item_\d+:(.+)$/) {
            $label = $1;
            $label =~ s/_/ /g;
        }
        my ($item) = grep { lc($_->{value}) eq lc($label) } @{ $hash->{helper}{items} };
        return undef unless $item;
        myAlexaShopping_DeleteItem($hash, $item->{id}, $item->{version});
        return undef;
    }

    if ($cmd eq "clearList") {
        myAlexaShopping_ClearList($hash);
        return undef;
    }

    return undef;
}

##############################################################################
sub myAlexaShopping_Get {
    my ($hash, $name, $cmd, @args) = @_;

    my $get_list = "items:noArg list:noArg showLists:noArg";
    return "unknown argument $cmd, choose one of $get_list" if $cmd eq "?";

    # items: rohes JSON-Array aus helper (maschinenlesbar)
    if ($cmd eq "items") {
        return encode_json($hash->{helper}{items} // []);
    }

    # list: lesbare Textliste der aktiven Items, eine Zeile pro Eintrag
    if ($cmd eq "list") {
        my $items = $hash->{helper}{items} // [];
        return "(Liste leer)" unless @{$items};
        my $out = "";
        my $i = 1;
        for my $item (@{$items}) {
            $out .= sprintf("%2d. %s\n", $i++, $item->{value});
        }
        chomp $out;
        return $out;
    }

    # showLists: alle verfuegbaren Alexa-Listen anzeigen (aus Cache)
    if ($cmd eq "showLists") {
        my $lists = $hash->{helper}{available_lists} // [];
        unless (@{$lists}) {
            return "(noch keine Listen bekannt - bitte erst set update ausfuehren)";
        }
        my $active = $hash->{helper}{list_id} // "";
        my $out = "";
        for my $lst (@{$lists}) {
            my $marker = ($lst->{id} eq $active) ? " <== aktiv" : "";
            $out .= sprintf("%-40s  id=%s%s\n", $lst->{name}, $lst->{id}, $marker);
        }
        chomp $out;
        return $out;
    }

    return "unknown argument $cmd, choose one of $get_list";
}

##############################################################################
# Timer
##############################################################################
sub myAlexaShopping_Timer {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    return if IsDisabled($name);

    myAlexaShopping_FetchListId($hash);

    my $interval = AttrVal($name, "interval", $hash->{helper}{interval});
    InternalTimer(gettimeofday() + $interval, "myAlexaShopping_Timer", $hash, 0);
}

##############################################################################
# Cookie laden aus JSON-Datei
# Erwartet: { "localCookie": "session-id=...; csrf=12345678; ..." }
##############################################################################
sub myAlexaShopping_LoadCookie {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my $file = AttrVal($name, "cookie_file", $hash->{helper}{cookie_file});

    unless (-f $file) {
        myAlexaShopping_Error($hash, "Cookie-Datei nicht gefunden: $file");
        return 0;
    }

    open(my $fh, "<:utf8", $file) or do {
        myAlexaShopping_Error($hash, "Kann Cookie-Datei nicht öffnen: $!");
        return 0;
    };
    local $/;
    my $raw = <$fh>;
    close($fh);

    my $data = eval { decode_json($raw) };
    if ($@) {
        myAlexaShopping_Error($hash, "Cookie-Datei JSON-Fehler: $@");
        return 0;
    }

    my $cookie_str = $data->{localCookie} // $data->{cookie} // "";
    unless ($cookie_str) {
        myAlexaShopping_Error($hash, "Kein 'localCookie' in $file");
        return 0;
    }

    $hash->{helper}{cookie} = $cookie_str;
    Log3($name, 4, "AlexaShopping ($name): Cookie geladen aus $file");
    return 1;
}

##############################################################################
# Header-Hash aufbauen (CSRF aus Cookie extrahieren)
##############################################################################
sub myAlexaShopping_BuildHeader {
    my ($hash) = @_;
    my $cookie = $hash->{helper}{cookie};

    my $csrf = "";
    $csrf = $1 if $cookie =~ /csrf=([^;]+)/;
    $csrf =~ s/^\s+|\s+$//g;

    my $hdr = "Content-Type: application/json\r\n"
            . "Accept: application/json\r\n"
            . "User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
            . "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36\r\n"
            . "Accept-Language: de-DE,de;q=0.9\r\n"
            . "Cookie: $cookie";
    $hdr .= "\r\ncsrf: $csrf" if $csrf;
    return $hdr;
}

##############################################################################
# Step 1: Listen-ID ermitteln
##############################################################################
sub myAlexaShopping_FetchListId {
    my ($hash) = @_;
    my $name = $hash->{NAME};

    unless ($hash->{helper}{cookie}) {
        return unless myAlexaShopping_LoadCookie($hash);
    }

    # Wenn list_id bekannt, direkt zu Items springen
    if ($hash->{helper}{list_id}) {
        myAlexaShopping_FetchItems($hash);
        return;
    }

    my $amazon_url = AttrVal($name, "amazon_url", $hash->{helper}{amazon_url});
    my $url = "https://www.$amazon_url/alexashoppinglists/api/v2/lists/fetch";

    readingsSingleUpdate($hash, "state", "updating", 1);
    Log3($name, 5, "myAlexaShopping ($name): FetchListId $url");

    HttpUtils_NonblockingGet({
        url      => $url,
        method   => "POST",
        header   => myAlexaShopping_BuildHeader($hash),
        data     => "{}",
        timeout  => 30,
        hash     => $hash,
        callback => \&myAlexaShopping_FetchListId_CB,
    });
}

sub myAlexaShopping_FetchListId_CB {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        myAlexaShopping_Error($hash, "FetchListId: $err");
        return;
    }

    my $json = eval { decode_json($data) };
    if ($@) {
        myAlexaShopping_Error($hash, "FetchListId JSON: $@ | $data");
        return;
    }

    my $lists = $json->{listInfoList} // [];
    unless (@{$lists}) {
        myAlexaShopping_Error($hash, "FetchListId: keine Listen. Response: $data");
        return;
    }

    my $target = lc($hash->{helper}{list_name});
    my $list_id = "";

    # Alle Listen cachen fuer showLists
    my @all_lists;
    for my $lst (@{$lists}) {
        my $lname = lc($lst->{listName} // $lst->{listType} // "");
        my $lid   = $lst->{listId} // "";
        Log3($name, 4, "myAlexaShopping ($name): Liste '$lname' (id=$lid)");
        push @all_lists, { name => $lname, id => $lid };
        $list_id = $lid if $lname eq $target;
    }
    $hash->{helper}{available_lists} = \@all_lists;

    unless ($list_id) {
        $list_id = $lists->[0]{listId} // "";
        Log3($name, 3, "AlexaShopping ($name): '$target' nicht gefunden, nutze erste (id=$list_id)");
    }

    $hash->{helper}{list_id} = $list_id;
    myAlexaShopping_FetchItems($hash);
}

##############################################################################
# Step 2: Items laden
##############################################################################
sub myAlexaShopping_FetchItems {
    my ($hash) = @_;
    my $name = $hash->{NAME};
    my $lid  = $hash->{helper}{list_id};
    my $amazon_url = AttrVal($name, "amazon_url", $hash->{helper}{amazon_url});
    my $url  = "https://www.$amazon_url/alexashoppinglists/api/v2/lists/$lid/items/fetch";

    Log3($name, 5, "AlexaShopping ($name): FetchItems $url");

    HttpUtils_NonblockingGet({
        url      => $url,
        method   => "POST",
        header   => myAlexaShopping_BuildHeader($hash),
        data     => '{"limit":100}',
        timeout  => 30,
        hash     => $hash,
        callback => \&myAlexaShopping_FetchItems_CB,
    });
}

sub myAlexaShopping_FetchItems_CB {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        myAlexaShopping_Error($hash, "FetchItems: $err");
        return;
    }

    my $json = eval { decode_json($data) };
    if ($@) {
        myAlexaShopping_Error($hash, "FetchItems JSON: $@ | $data");
        return;
    }

    my @active;
    for my $i (@{ $json->{itemInfoList} // [] }) {
        next if ($i->{itemStatus} // "") eq "COMPLETE";
        my $val = $i->{itemName} // "";
        $val = encode_utf8($val) if utf8::is_utf8($val);
        push @active, {
            id      => $i->{itemId}   // "",
            value   => $val,
            version => $i->{version}  // 1,
        };
    }

    $hash->{helper}{items} = \@active;

    my $ts    = strftime("%Y-%m-%d %H:%M:%S", localtime);
    my $count = scalar @active;

    my $old_count = ReadingsVal($name, "item_count", 0);

    my $comma_list = $count ? join(", ", map { ucfirst($_->{value}) } @active) : "(leer)";

    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "state",       $comma_list);
    readingsBulkUpdate($hash, "item_count",  $count);
    readingsBulkUpdate($hash, "last_update", $ts);

    # Einzelne Items als item_01, item_02, ... schreiben
    for my $idx (0 .. $#active) {
        my $rname = sprintf("item_%02d", $idx + 1);
        readingsBulkUpdate($hash, $rname, ucfirst($active[$idx]{value}));
    }

    readingsEndUpdate($hash, 1);

    if ($old_count > $count) {
        for my $idx ($count + 1 .. $old_count) {
            my $rname = sprintf("item_%02d", $idx);
            readingsDelete($hash, $rname);
        }
    }

    Log3($name, 4, "myAlexaShopping ($name): $count aktive Items geladen");
}

##############################################################################
# Item hinzufügen
##############################################################################
sub myAlexaShopping_AddItem {
    my ($hash, $value) = @_;
    my $name = $hash->{NAME};

    unless ($hash->{helper}{list_id}) {
        $hash->{helper}{pending_add} = $value;
        myAlexaShopping_FetchListId($hash);
        return;
    }

    my $lid   = $hash->{helper}{list_id};
    my $amazon_url = AttrVal($name, "amazon_url", $hash->{helper}{amazon_url});
    my $url   = "https://www.$amazon_url/alexashoppinglists/api/v2/lists/$lid/items";
    utf8::downgrade($value) if utf8::is_utf8($value);
    utf8::decode($value);
    my $body  = encode_json({
        items => [{ itemName => $value, quantity => "1", itemType => "KEYWORD" }]
    });

    Log3($name, 4, "myAlexaShopping ($name): addItem '$value'");

    HttpUtils_NonblockingGet({
        url      => $url,
        method   => "POST",
        header   => myAlexaShopping_BuildHeader($hash),
        data     => $body,
        timeout  => 30,
        hash     => $hash,
        callback => \&myAlexaShopping_AddItem_CB,
    });
}

sub myAlexaShopping_AddItem_CB {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        myAlexaShopping_Error($hash, "AddItem: $err");
        return;
    }
    Log3($name, 4, "myAlexaShopping ($name): Item hinzugefügt, lade Liste neu");
    myAlexaShopping_FetchItems($hash);
}

##############################################################################
# Item löschen
##############################################################################
sub myAlexaShopping_DeleteItem {
    my ($hash, $item_id, $version) = @_;
    my $name = $hash->{NAME};

    my $lid  = $hash->{helper}{list_id};
    my $amazon_url = AttrVal($name, "amazon_url", $hash->{helper}{amazon_url});
    my $url  = "https://www.$amazon_url/alexashoppinglists/api/v2/lists/$lid/items/$item_id?version=$version";

    Log3($name, 4, "myAlexaShopping ($name): deleteItem id=$item_id v=$version");

    HttpUtils_NonblockingGet({
        url      => $url,
        method   => "DELETE",
        header   => myAlexaShopping_BuildHeader($hash),
        timeout  => 30,
        hash     => $hash,
        callback => \&myAlexaShopping_DeleteItem_CB,
    });
}

sub myAlexaShopping_DeleteItem_CB {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        myAlexaShopping_Error($hash, "DeleteItem: $err");
        return;
    }
    Log3($name, 4, "myAlexaShopping ($name): Item gelöscht");
    myAlexaShopping_FetchItems($hash);
}

##############################################################################
# ClearList: alle aktiven Items sequenziell löschen
##############################################################################
sub myAlexaShopping_ClearList {
    my ($hash) = @_;
    my $name  = $hash->{NAME};

    my @items = @{ $hash->{helper}{items} };
    unless (@items) {
        Log3($name, 3, "myAlexaShopping ($name): clearList - Liste bereits leer");
        return;
    }

    my $first = shift @items;
    $hash->{helper}{clear_queue} = \@items;
    myAlexaShopping_DeleteQueued($hash, $first->{id}, $first->{version});
}

sub myAlexaShopping_DeleteQueued {
    my ($hash, $item_id, $version) = @_;
    my $name = $hash->{NAME};
    my $lid  = $hash->{helper}{list_id};
    my $amazon_url = AttrVal($name, "amazon_url", $hash->{helper}{amazon_url});
    my $url  = "https://www.$amazon_url/alexashoppinglists/api/v2/lists/$lid/items/$item_id?version=$version";

    HttpUtils_NonblockingGet({
        url      => $url,
        method   => "DELETE",
        header   => myAlexaShopping_BuildHeader($hash),
        timeout  => 30,
        hash     => $hash,
        callback => \&myAlexaShopping_DeleteQueued_CB,
    });
}

sub myAlexaShopping_DeleteQueued_CB {
    my ($param, $err, $data) = @_;
    my $hash = $param->{hash};
    my $name = $hash->{NAME};

    if ($err) {
        myAlexaShopping_Error($hash, "ClearList DeleteItem: $err");
        return;
    }

    my $queue = $hash->{helper}{clear_queue} // [];
    if (@{$queue}) {
        my $next = shift @{$queue};
        $hash->{helper}{clear_queue} = $queue;
        myAlexaShopping_DeleteQueued($hash, $next->{id}, $next->{version});
    } else {
        Log3($name, 3, "myAlexaShopping ($name): clearList abgeschlossen");
        myAlexaShopping_FetchItems($hash);
    }
}

##############################################################################
# Fehlerbehandlung
##############################################################################
sub myAlexaShopping_Error {
    my ($hash, $msg) = @_;
    my $name = $hash->{NAME};
    Log3($name, 2, "myAlexaShopping ($name): ERROR: $msg");
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "state",      "error");
    readingsBulkUpdate($hash, "last_error", $msg);
    readingsEndUpdate($hash, 1);
}

1;

=pod
=item device
=item summary Alexa Shopping List via unofficial V2 API
=item summary_DE Alexa Einkaufsliste über die inoffizielle V2 API

=begin html

<a name="myAlexaShopping"></a>
<h3>myAlexaShopping</h3>
<ul>
  FHEM-Modul zur Verwaltung der Alexa Einkaufsliste über die inoffizielle Alexa V2 API.
  Authentifizierung via Cookie-Datei (z.B. aus dem ioBroker alexa2-Adapter).

  <br><br>
  <b>Define</b>
  <ul><code>define &lt;name&gt; myAlexaShopping [Listenname]</code></ul>

  <br>
  <b>Attribute</b>
  <ul>
    <li><code>amazon_url</code> — Amazon Domain (default: amazon.de)</li>
    <li><code>cookie_file</code> — Pfad zur alexa_cookie.json</li>
    <li><code>interval</code> — Polling-Intervall in Sekunden (default: 60)</li>
    <li><code>disable</code> — 1 deaktiviert das Polling</li>
  </ul>

  <br>
  <b>Set</b>
  <ul>
    <li><code>update</code> — Liste sofort neu laden</li>
    <li><code>addItem &lt;text&gt;</code> — Item hinzufügen</li>
    <li><code>deleteItem &lt;text&gt;</code> — Item per Name löschen (case-insensitiv)</li>
    <li><code>deleteItemById &lt;id&gt;</code> — Item per Alexa-ID löschen</li>
    <li><code>deleteItemByNr</code> — Item per Dropdown löschen</li>
    <li><code>clearList</code> — Alle Items löschen</li>
    <li><code>reloadCookie</code> — Cookie neu einlesen</li>
  </ul>

  <br>
  <b>Get</b>
  <ul>
    <li><code>list</code> — Lesbare Textliste</li>
    <li><code>items</code> — JSON-Array der aktiven Items</li>
    <li><code>showLists</code> — Alle verfügbaren Alexa-Listen</li>
  </ul>

  <br>
  <b>Readings</b>
  <ul>
    <li><code>state</code> — Kommaliste aktiver Items | error | updating | initialized</li>
    <li><code>item_01..XX</code> — Einzelne Items</li>
    <li><code>item_count</code> — Anzahl aktiver Items</li>
    <li><code>last_update</code> — Letzter erfolgreicher Sync</li>
    <li><code>last_error</code> — Letzter Fehler</li>
  </ul>

  <br>
  <b>Cookie-Datei Format</b> (alexa_cookie.json):
  <pre>{ "localCookie": "session-id=...; csrf=12345678; ..." }</pre>
</ul>
=end html
=cut
