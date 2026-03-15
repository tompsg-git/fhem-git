##############################################
# $Id: 99_myAttrRoom.pm 0002 2026-02-23 18:58:00Z tompsg $
# FORK: Unterstützung für room +/-/= mit DevSpecs
##############################################
package main;

use strict;
use warnings;
use POSIX;

# Variable für die Sicherung der Originalfunktion
use vars qw($oldCommandAttr);

sub myAttrRoom_Initialize($$) {
    my ($hash) = @_;
    Log3(undef, 1, "myAttrRoom: custom CommandAttr hook loaded - support for room +/-/= enabled");
}

{
  no warnings 'redefine';
  
  # Sicherung der originalen Funktion (einmalig beim Laden)
  if (!defined($oldCommandAttr)) {
      $oldCommandAttr = \&main::CommandAttr;
  }

  # Überlagerung der Funktion CommandAttr
  *main::CommandAttr = sub {
    my ($cl, $param) = @_;
    
    # Zerlegen des Befehls (Device, Attribut, Neuer Wert)
    my ($dev, $attrName, $newVal) = split("[ \t]+", $param, 3);

    # Wir springen sofort raus, wenn:
    # - kein Attributname vorhanden ist
    # - es nicht um 'room' geht
    # - eine Option wie -a oder -silent verwendet wird (erkannt am führenden - in $dev)
    if (!$attrName || $attrName ne "room" || ($dev && $dev =~ /^-/)) {
        return $oldCommandAttr->($cl, $param);
    } 
    
    # Prüfung: Wenn das erste Zeichen +, - oder = ist
    if ($newVal && $newVal =~ /^[\+\-\=]/) {

        # Prüfung: Abbruch bei Komma (mehrere Räume nicht erlaubt)
        if (substr($newVal, 1) =~ /,/) {
            return "Fehler: Mehrere Räume (Komma) sind bei +/-/= nicht erlaubt!";
        }

        my $modifier = substr($newVal, 0, 1);
        my $payload = substr($newVal, 1);
        $payload =~ s/^\s+|\s+$//g;
        
        if (length($payload) == 0) {
            return "Fehler: Keine Daten nach $modifier angegeben!";
        }
 
        # Fehler: Ziel nicht auffindbar
        my @devices = devspec2array($dev);
        if (scalar @devices == 0) {
             return "Fehler: Device/DevSpec $dev nicht gefunden!";
        }

        # --- VERARBEITUNG ---
        foreach my $singleDev (@devices) {
            # Aktuelle Räume des Devices laden
            my $currentRooms = $attr{$singleDev}{room} // "";
            my @roomList = split(',', $currentRooms);
           
            if ($modifier eq "+") {
                push(@roomList, $payload) unless grep { $_ eq $payload } @roomList;
            } 
            elsif ($modifier eq "-") {
                @roomList = grep { $_ ne $payload } @roomList;
            }
            elsif ($modifier eq "=") {
                # Tauschlogik: Nutzt Logik von - und +
                my ($oldR, $newR) = split('=', $payload, 2);
                if (!$newR) {
                    return "Fehler: Syntax für Tausch ist '=alterRaum=neuerRaum'";
                }
                @roomList = grep { $_ ne $oldR } @roomList;
                push(@roomList, $newR) unless grep { $_ eq $newR } @roomList;
            }

            # Bereinigung: Leere Einträge entfernen
            @roomList = grep { length($_) > 0 } @roomList;
            # Sortierung: Alphabetisch (Standard / Case-Sensitive)
            @roomList = sort { $a cmp $b } @roomList;
            
            # Wenn kein Raum mehr übrig ist: Attribut komplett löschen
            if (scalar @roomList == 0) {
                Log 3, "myAttrRoom: Letzter Raum entfernt, lösche Attribut room für $singleDev";
                main::CommandDeleteAttr($cl, "$singleDev room");
            } else {
                my $finalRooms = join(',', @roomList);
                Log 4, "myAttrRoom: $singleDev -> neue Räume: $finalRooms";
                $oldCommandAttr->($cl, "$singleDev room $finalRooms");
            }
        }
        return undef; # Erfolg
    }
 
    # Aufruf der Originallogik
    return $oldCommandAttr->($cl, $param);
  };
}

1;