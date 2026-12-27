# The Kindle reader built from pinned ru.wikisource texts and pictures.json,
# and Flatland from a pinned Project Gutenberg text with the author's figures;
# plus the font test page (/fonts) with its two pinned fonts.
# Separate from the module so the flake checks can build it on any system:
# build.js fails on a picture anchor that does not resolve, and CI only
# evaluates rpi5-full, so this is where a bad anchor is caught before merge.
{ pkgs }:

let
  # https://ru.wikisource.org/wiki/Пятнадцатилетний_капитан_(Верн;_Петров), revision 5648532 (2025-09-10).
  bookText = pkgs.fetchurl {
    name = "pyatnadcatiletniy-kapitan-5648532.wiki";
    url = "https://ru.wikisource.org/w/index.php?title=%D0%9F%D1%8F%D1%82%D0%BD%D0%B0%D0%B4%D1%86%D0%B0%D1%82%D0%B8%D0%BB%D0%B5%D1%82%D0%BD%D0%B8%D0%B9_%D0%BA%D0%B0%D0%BF%D0%B8%D1%82%D0%B0%D0%BD_(%D0%92%D0%B5%D1%80%D0%BD;_%D0%9F%D0%B5%D1%82%D1%80%D0%BE%D0%B2)&oldid=5648532&action=raw";
    hash = "sha256-d0AwVZ8mMntCwc332ExSPII1VWOSJh6SQWmeRXIaUlw=";
  };

  # https://ru.wikisource.org/wiki/Капитанская_дочка_(Пушкин)/1978_(СО), revision 5754617 (2026-10-03).
  dochkaText = pkgs.fetchurl {
    name = "kapitanskaya-dochka-5754617.wiki";
    url = "https://ru.wikisource.org/w/index.php?title=%D0%9A%D0%B0%D0%BF%D0%B8%D1%82%D0%B0%D0%BD%D1%81%D0%BA%D0%B0%D1%8F_%D0%B4%D0%BE%D1%87%D0%BA%D0%B0_(%D0%9F%D1%83%D1%88%D0%BA%D0%B8%D0%BD)/1978_(%D0%A1%D0%9E)&oldid=5754617&action=raw";
    hash = "sha256-H+sKr73LfI/4RCEc6sJvDl/E85tfLJut9KYksEJhy/Q=";
  };

  # M. A. Engelhardt (1861–1915), Soikin, St Petersburg, 1911, Wikisource revision 5783244.
  tomText = pkgs.fetchurl {
    name = "tom-sawyer-5783244.wiki";
    url = "https://ru.wikisource.org/w/index.php?oldid=5783244&action=raw";
    hash = "sha256-NTE7lAZ31ARdCQ40kMMpc06CGof+CG+xH1+fcJpPvQg=";
  };

  # Flatland (Abbott, 1884), Project Gutenberg #201. Gutenberg rewrites its files in place
  # (pg201.txt changed on 2026-10-01), so both the text and the figures come from fixed
  # Wayback Machine captures ("id_" = the original bytes, no Wayback wrapper).
  flatlandText = pkgs.fetchurl {
    name = "flatland-pg201-20251224.txt";
    url = "https://web.archive.org/web/20251224171016id_/https://www.gutenberg.org/cache/epub/201/pg201.txt";
    hash = "sha256-zsu0/tuquTT1bjCZ3GroEe8tAE6d1VDX/aKOFoVs/hU=";
  };

  # The author's line drawings from the HTML edition (pg201-images.html, captured 2025-11-30).
  flatlandFigure = name: ts: hash: {
    name = "${name}.png";
    path = pkgs.fetchurl {
      name = "flatland-${name}.png";
      url = "https://web.archive.org/web/${ts}id_/https://www.gutenberg.org/cache/epub/201/images/${name}.png";
      inherit hash;
    };
  };
  flatlandFigures = pkgs.linkFarm "flatland-figures" [
    (flatlandFigure "ill_001" "20251130055500" "sha256-y3cXT69z397RBm7Ie1N4OpkurYzkUB0xTcyHgtC/BIU=")
    (flatlandFigure "ill_002" "20251130055500" "sha256-VGyZ322Rft0INolPA8IMG+l4K/d8Sj1O5Calct6LE9c=")
    (flatlandFigure "ill_003" "20251130055500" "sha256-nup1QpB0ffc2rtAmIxkRJlMgq8UBifw3EUO+z9yl2mE=")
    (flatlandFigure "ill_004" "20251130055500" "sha256-MXfKbz+CjL88joBClR/oIE+xLkkhMmow/L9VvGuIuws=")
    (flatlandFigure "ill_005" "20251130055500" "sha256-P3Z7BNBhhr/wDqcT1W63kxIleRkrhogguyWZl3B26ns=")
    (flatlandFigure "ill_006" "20251130055500" "sha256-qyPvhW3vKMbaPqyhxah4NwGKY9TkS2XbLSniQbTTTKw=")
    (flatlandFigure "ill_007" "20251130055500" "sha256-lN0O6XmItfx9MndmkkHXHMAHRcFclxmjtKC71rwjV/0=")
    (flatlandFigure "ill_008" "20251130055507" "sha256-NJd4PYV9of7BOrk31Gs7VfCButtgI5zWTupdx3cuOS8=")
    (flatlandFigure "ill_009" "20251130055507" "sha256-vK68DFrc+7BE7M3RrbnJWZ1zqMARCbwHTjh1R4dn7cQ=")
    (flatlandFigure "ill_010" "20251130055507" "sha256-qnvxciyVtBY2CLCIUDeMkb7WMXHeSJpQYViDg/ih7ok=")
    (flatlandFigure "ill_intro" "20251130055500" "sha256-yelbTN4+x6L/izmUVoUPIyJycr7Bb71G+On0pg9I4jU=")
    (flatlandFigure "ill_ending" "20251130055507" "sha256-VfqCeP9HOe5BUCVs6f/1Sb1gv+x70HLWgNX875QKYxg=")
  ];

  # The two candidate fonts of the test page (/fonts), unmodified: Literata and Bitter as the
  # ebook-fonts project prepares them for e-readers. Both are under the SIL Open Font License 1.1,
  # which wants its text and the copyright notice kept with the files; the license texts come
  # from Google Fonts, because ebook-fonts carries only a reference to them inside each font.
  ebookFont = file: hash: pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/nicoverbruggen/ebook-fonts/f875aca16d3e871a01af52c854b67bc7f7abce9d/fonts/${file}.ttf";
    inherit hash;
  };
  fontLicense = family: hash: pkgs.fetchurl {
    name = "${family}-OFL.txt";
    url = "https://raw.githubusercontent.com/google/fonts/d50d12f162efc7bde4ce60f64b03949c56c9f317/ofl/${family}/OFL.txt";
    inherit hash;
  };
  fonts = pkgs.linkFarm "kindle-test-fonts" {
    "literata-regular.ttf" = ebookFont "extra/NV_Literata-Regular" "sha256-2lPTq5NWhVdmcMsx0tyIL3nOCdSBuVU/8JNUiaXNBHs=";
    "literata-italic.ttf" = ebookFont "extra/NV_Literata-Italic" "sha256-7HkEiZKR5n/dRg84fUKIGFedTg6im9n4JNvl6LNMAuM=";
    "literata-ofl.txt" = fontLicense "literata" "sha256-h0KWNgTNidyBQ3gRqFABj8A7K/rWhtdCLII1lnyHYU4=";
    "bitter-regular.ttf" = ebookFont "core/NV_Bitter-Regular" "sha256-PLAmNrW2gZ//otDgLwr3Okpty6nB8QteKiSRKdHUnxg=";
    "bitter-italic.ttf" = ebookFont "core/NV_Bitter-Italic" "sha256-d2Hs5IxFvrkXe2O+mtHYSv+YkP5ohGv7sKcdfEdoOmg=";
    "bitter-ofl.txt" = fontLicense "bitter" "sha256-FSoeKD4jtCxJQNpMcvL1vrqheWnLd8dtevBZA4RgBvE=";
  };
in
pkgs.runCommand "kindle-reader" { nativeBuildInputs = [ pkgs.nodejs ]; } ''
  node ${./test.js} ${./build.js} ${./page.tpl.html} ${bookText} ${dochkaText} ${./pictures.json} ${tomText} \
    ${flatlandText} ${flatlandFigures} ${fonts} ${./server.js}
  node ${./build.js} ${./page.tpl.html} $out ${bookText} ${dochkaText} ${./pictures.json} ${tomText} \
    ${flatlandText} ${flatlandFigures} ${fonts}
''
