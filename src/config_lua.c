#include <lua.h>
#include <lauxlib.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if LUA_VERSION_NUM != 505 || LUA_VERSION_RELEASE_NUM < 50501
#error "Sessions config requires Lua 5.5.1 or a compatible 5.5 patch release"
#endif

enum { heap_limit = 1024 * 1024, instruction_limit = 100000, host_capacity = 15 };
struct request {
    const char *source;
    size_t length;
    char *host;
    uint8_t *host_length;
    uint16_t *port;
};

static void *allocate(void *state, void *ptr, size_t old_size, size_t size) {
    size_t *used = state;
    if (!ptr) old_size = 0; /* Lua puts a type tag here for new allocations. */
    if (old_size > *used) abort();
    if (!size) {
        free(ptr);
        *used -= old_size;
        return NULL;
    }
    if (size > heap_limit - (*used - old_size)) return NULL;
    void *result = realloc(ptr, size);
    if (result) *used = *used - old_size + size;
    return result;
}

static void limit(lua_State *lua, lua_Debug *debug) {
    (void)debug;
    luaL_error(lua, "config instruction limit");
}

static void field(lua_State *lua, const char *name) {
    lua_pushstring(lua, name);
    lua_rawget(lua, -2);
}

static int key_is(lua_State *lua, const char *key) {
    size_t length = 0;
    if (lua_type(lua, -2) != LUA_TSTRING) return 0;
    const char *bytes = lua_tolstring(lua, -2, &length);
    return length == strlen(key) && !memcmp(bytes, key, length);
}

static int evaluate(lua_State *lua) {
    struct request *r = lua_touserdata(lua, 1);
    if (luaL_loadbufferx(lua, r->source, r->length, "sessions config", "t") != LUA_OK)
        return lua_error(lua);
    lua_call(lua, 0, 1);
    luaL_checktype(lua, -1, LUA_TTABLE);
    lua_pushnil(lua);
    while (lua_next(lua, -2)) {
        if (!key_is(lua, "listen")) return luaL_error(lua, "unknown config field");
        lua_pop(lua, 1);
    }

    field(lua, "listen");
    luaL_checktype(lua, -1, LUA_TTABLE);
    lua_pushnil(lua);
    while (lua_next(lua, -2)) {
        if (!key_is(lua, "host") && !key_is(lua, "port"))
            return luaL_error(lua, "unknown listen field");
        lua_pop(lua, 1);
    }

    field(lua, "host");
    luaL_checktype(lua, -1, LUA_TSTRING);
    size_t length = 0;
    const char *host = lua_tolstring(lua, -1, &length);
    if (!length || length > host_capacity) return luaL_error(lua, "invalid host length");
    memcpy(r->host, host, length);
    lua_pop(lua, 1);

    field(lua, "port");
    if (!lua_isinteger(lua, -1)) return luaL_error(lua, "integer port required");
    lua_Integer port = lua_tointeger(lua, -1);
    if (port < 0 || port > UINT16_MAX) return luaL_error(lua, "port outside range");
    *r->host_length = (uint8_t)length;
    *r->port = (uint16_t)port;
    return 0;
}

int sessions_config_load(
    const char *source, size_t length, char *host, uint8_t *host_length, uint16_t *port
) {
    size_t used = 0;
    struct request request = { source, length, host, host_length, port };
    lua_State *lua = lua_newstate(allocate, &used, 0x582904u);
    if (!lua) return 0;
    /* No standard libraries, host functions, I/O or retained callbacks. */
    lua_pushcfunction(lua, evaluate);
    lua_pushlightuserdata(lua, &request);
    lua_sethook(lua, limit, LUA_MASKCOUNT, instruction_limit);
    int status = lua_pcall(lua, 1, 0, 0);
    lua_close(lua);
    return status == LUA_OK;
}
