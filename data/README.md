# Data

`build_nj_places.py` builds the New Jersey food and drink catalogue that ships inside the iOS app
(`ios/PoBI/Resources/nj_places.tsv`) from Overture Maps Places. `.github/workflows/catalogue.yml`
reruns it on the 22nd of each month with Overture's newest release, commits it to main, and
starts the TestFlight build and the server's place load. By hand:

    pip install pyarrow
    python3 data/build_nj_places.py latest     # or a release such as 2026-12-16.0

The release in use is in `catalogue_release.txt`.

It keeps places whose address is in New Jersey, whose category is under `food_and_drink` or is a convenience store (Wawa, QuickChek, 7-Eleven and the like), that
aren't marked permanently closed or named as closed (like "7-Eleven - Closed"), and whose
Overture confidence is at least 0.5.

`load_places.py` loads the catalogue into the server. Places the new catalogue no longer lists
are marked closed there. Players can also report a place closed or replaced in the app (D23);
those changes reach phones through the server's `place_changes` list, without an app update,
and stay in force even while Overture still lists the old place.
