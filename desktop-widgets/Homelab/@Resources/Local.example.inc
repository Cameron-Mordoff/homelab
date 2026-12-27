; Copy this file to Local.inc and fill in your own values. Git ignores Local.inc.

[Variables]
; The server that runs Prometheus and InfluxDB
Host=192.168.1.10
; Memory of the graphics card, in MB
VramTotalMB=8192

; For the weather. One decimal is about 10 km, close enough
Latitude=40.7
Longitude=-74.0
Place=New York

; Tides: a NOAA station of type "R" (tidesandcurrents.noaa.gov), and a spot just off the coast
TideStation=8518750
TidePlace=The Battery
SeaLatitude=40.5
SeaLongitude=-73.9

; Rack: the four drive bays, left to right, top row first. BaySerial is the end of the
; drive's serial number, because names like sdb can change when the server restarts
ServerName=Tower
Bay1=Parity
BaySerial1=AAAA
BaySize1=12 TB
BayType1=SATA 7.2K
Bay2=Disk 1
BaySerial2=BBBB
BaySize2=12 TB
BayType2=SATA 7.2K
Bay3=Disk 2
BaySerial3=CCCC
BaySize3=12 TB
BayType3=SATA 7.2K
Bay4=Cache
BaySerial4=DDDD
BaySize4=1 TB
BayType4=NVMe SSD
