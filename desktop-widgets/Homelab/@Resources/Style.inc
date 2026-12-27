; Look shared by all Homelab widgets. Change a value, then right-click a widget >
; Refresh all. Addresses and location are in Local.inc.

[Variables]
Font=Segoe UI

; Card
W=400
Surface=25,25,25,232
Border=255,255,255,26

; Text
Ink=239,239,239
Ink2=170,170,170

; Data
Accent=51,140,237
AccentWash=51,140,237,36
Track=14,61,126
Second=231,102,36
Grid=62,62,62
Axis=84,84,84

; Status, always with an icon and words
Good=10,172,35
Warn=251,179,21
Bad=220,60,61

[Text]
FontFace=#Font#
FontSize=9
FontColor=#Ink#
AntiAlias=1
ClipString=1

[Quiet]
FontFace=#Font#
FontSize=9
FontColor=#Ink2#
AntiAlias=1

[Title]
FontFace=#Font#
FontSize=12
FontWeight=600
FontColor=#Ink#
AntiAlias=1

[Big]
FontFace=#Font#
FontSize=24
FontWeight=600
FontColor=#Ink#
AntiAlias=1

[Icon]
FontFace=Segoe Fluent Icons
FontSize=10
AntiAlias=1

[Bar]
Shape=Rectangle 0,0,#BarW#,8,4 | Fill Color #Track# | StrokeWidth 0
Shape2=Rectangle 0,0,0,8,4 | Fill Color #Accent# | StrokeWidth 0

; Hidden until there is something to draw
[Area]
Hidden=1
Shape=Line 0,#AreaH#,#AreaW#,#AreaH# | StrokeWidth 1 | Stroke Color #Axis#
Shape2=Path Fill | StrokeWidth 0 | Fill Color #AccentWash#
Shape3=Path Line | Fill Color 0,0,0,0 | StrokeWidth 2 | Stroke Color #Accent# | StrokeStartCap Round | StrokeEndCap Round | StrokeLineJoin Round
Shape4=Ellipse 0,0,0
Fill=0,0 | LineTo 0,0
Line=0,0 | LineTo 0,0
