// The head of "EVE Robot from WALL-E" by BIBON, CC BY 4.0
// (https://sketchfab.com/3d-models/eve-robot-from-wall-e-4aae75ef59b143929a4f6acfeccdfce4),
// cut from the full model at the neck and stored as a voxel grid. See Assets/CREDITS.md.

enum MascotVoxels {
    static let width = 17, depth = 13, height = 11

    /// One string per layer, top layer first. Rows are separated by `/`, front row first.
    /// `w` shell, `g` collar, `k` visor, `c` eye, `.` empty.
    static let layers: [String] = [
        "................./................./................./................./.....wwwwwww...../.....wwwwwww...../...wwwwwwwwwww.../.....wwwwwww...../.....wwwwwww...../................./................./................./.................",
        "................./................./................./.....wwwwwww...../....wwwwwwwww..../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../....wwwwwwwww..../.....wwwwwww...../................./................./.................",
        "................./.....kkkkkkk...../.....kkkkkkk...../...wwwwwwwwwww.../.wwwwwwwwwwwwwww./.wwwwwwwwwwwwwww./.wwwwwwwwwwwwwww./.wwwwwwwwwwwwwww./.wwwwwwwwwwwwwww./...wwwwwwwwwww.../.....wwwwwww...../.....wwwwwww...../.................",
        ".....kkkkkkk...../.....kwwwwwk...../..kkkwwwwwwwkkk../..kwwwwwwwwwwwk../wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/..wwwwwwwwwwwww../..wwwwwwwwwwwww../.....wwwwwww...../.....wwwwwww.....",
        ".....cckkkcc...../...kcwwwwwwwck.../..kwwwwwwwwwwwk../.wwwwwwwwwwwwwww./wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/.wwwwwwwwwwwwwww./..wwwwwwwwwwwww../...wwwwwwwwwww.../.....wwwwwww.....",
        "....kcckkkccc..../...kwwwwwwwwwk.../..kwwwwwwwwwwwk../.wwwwwwwwwwwwwww./wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/.wwwwwwwwwwwwwww./..wwwwwwwwwwwww../...wwwwwwwwwww.../....wwwwwwwww....",
        "....kkkkkkkkk..../...kwwwwwwwwwk.../..kwwwwwwwwwwwk../.wwwwwwwwwwwwwww./wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/.wwwwwwwwwwwwwww./..wwwwwwwwwwwww../...wwwwwwwwwww.../....wwwwwwwww....",
        "....kkkkkkkkk..../...kwwwwwwwwwk.../..kwwwwwwwwwwwk../.wwwwwwwwwwwwwww./wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/.wwwwwwwwwwwwwww./..wwwwwwwwwwwww../...wwwwwwwwwww.../....wwwwwwwww....",
        "....wkkkkkkkw..../...wwwwwwwwwww.../..wwwwwwwwwwwww../.wwwwwwwwwwwwwww./wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/wwwwwwwwwwwwwwwww/.wwwwwwwwwwwwwww./..wwwwwwwwwwwww../...wwwwwwwwwww.../.................",
        ".....wwwwwww...../....wwkkkkkww..../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../..wwwwwwwwwwwww../................./.................",
        "................./................./....ggggggggg..../...ggggggggggg.../..ggggggggggggg../..ggggggggggggg../..ggggggggggggg../..ggggggggggggg../..ggggggggggggg../...ggggggggggg.../....ggggggggg..../................./.................",
    ]
}
