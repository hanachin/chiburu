{
  abbrev = {
    version = "0.1.2";
    groups = [ "default" ];
    platforms = [];
    dependencies = [  ];
    source = { type = "gem"; remotes = [ "https://rubygems.org" ]; sha256 = "sha256-rRtOqq7Uy3ItVoTWOUnkveHTTyqV4g25Ouz+fLrHQkI="; };
  };
  logger = {
    version = "1.7.0";
    groups = [ "default" ];
    platforms = [];
    dependencies = [  ];
    source = { type = "gem"; remotes = [ "https://rubygems.org" ]; sha256 = "sha256-GW7ex8xEtmz7QPl1XOEbOS8h95Z2lq8V0nTd5+3/AgM="; };
  };
  rake = {
    version = "13.3.1";
    groups = [ "default" ];
    platforms = [];
    dependencies = [  ];
    source = { type = "gem"; remotes = [ "https://rubygems.org" ]; sha256 = "sha256-jJ6J0J9momoBJk5+NIDsBgfwxJeoYe8WBjYEsbCOsZw="; };
  };
  prism = {
    version = "1.9.0";
    groups = [ "default" ];
    platforms = [];
    dependencies = [  ];
    source = { type = "gem"; remotes = [ "https://rubygems.org" ]; sha256 = "sha256-e1MMap+SwkMAAUkZydy8BVv0zfUewwrtCZsGzWZ074U="; };
  };
  minitest = {
    version = "6.0.0";
    groups = [ "default" ];
    platforms = [];
    dependencies = [ "prism" ];
    source = { type = "gem"; remotes = [ "https://rubygems.org" ]; sha256 = "sha256-TKWX/B1zXqGNK0uYxfsdWm2kpvNd3zK9X6Pt7TOkU74="; };
  };
  rbs = {
    version = "3.4.0";
    groups = [ "default" ];
    platforms = [];
    dependencies = [ "abbrev" ];
    source = { type = "gem"; remotes = [ "https://rubygems.org" ]; sha256 = "sha256-UcYoSCqfpIq48UuGHMEJ9tfWM5zqzxrYJrAuwqmMi4A="; };
  };
}
