# SQLite (tenant and job state). The amalgamation is generated from the
# canonical sources with SQLite's bundled jimsh, so no Tcl is needed.
sources="sqlite"
prefix="sqlite-prefix"

build() {
  mkdir -p "$BUILD/sqlite" "$PREFIX/include" "$PREFIX/lib"
  cd "$BUILD/sqlite"
  "$VENDOR/sqlite/configure" --disable-tcl --disable-shared
  make sqlite3.c
  $CC -O2 -DSQLITE_THREADSAFE=1 -DSQLITE_DQS=0 -DSQLITE_OMIT_LOAD_EXTENSION \
    -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_SHARED_CACHE -DSQLITE_DEFAULT_FOREIGN_KEYS=1 \
    -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS \
    -DSQLITE_USE_ALLOCA -DHAVE_USLEEP=1 -c sqlite3.c -o sqlite3.o
  rm -f "$PREFIX/lib/libsqlite3.a"
  $AR rcs "$PREFIX/lib/libsqlite3.a" sqlite3.o
  cp sqlite3.h "$PREFIX/include/"
}
