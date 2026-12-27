package com.github.catvod.bean

import com.github.catvod.utils.SpiderJson

/**
 * Host stubs for the catvod bean classes FongMi-style spiders use
 * to build their JSON replies. Child-first loading means these run
 * only when the jar does not bundle its own bean package; field
 * names match the JSON keys verbatim so [Result.string] produces
 * the same shape the Gson-backed original does.
 */
class Vod {

    @JvmField var vod_id: String = ""
    @JvmField var vod_name: String = ""
    @JvmField var vod_pic: String = ""
    @JvmField var vod_remarks: String = ""
    @JvmField var vod_year: String = ""
    @JvmField var vod_area: String = ""
    @JvmField var vod_lang: String = ""
    @JvmField var vod_actor: String = ""
    @JvmField var vod_director: String = ""
    @JvmField var vod_content: String = ""
    @JvmField var vod_play_from: String = ""
    @JvmField var vod_play_url: String = ""
    @JvmField var vod_tag: String = ""
    @JvmField var type_id: String = ""
    @JvmField var type_name: String = ""

    constructor()

    constructor(id: String, name: String, pic: String, remarks: String) {
        vod_id = id
        vod_name = name
        vod_pic = pic
        vod_remarks = remarks
    }

    fun setVodId(value: String) { vod_id = value }
    fun setVodName(value: String) { vod_name = value }
    fun setVodPic(value: String) { vod_pic = value }
    fun setVodRemarks(value: String) { vod_remarks = value }
    fun setVodYear(value: String) { vod_year = value }
    fun setVodArea(value: String) { vod_area = value }
    fun setVodLang(value: String) { vod_lang = value }
    fun setVodActor(value: String) { vod_actor = value }
    fun setVodDirector(value: String) { vod_director = value }
    fun setVodContent(value: String) { vod_content = value }
    fun setVodPlayFrom(value: String) { vod_play_from = value }
    fun setVodPlayUrl(value: String) { vod_play_url = value }
    fun setVodTag(value: String) { vod_tag = value }
    fun setTypeId(value: String) { type_id = value }
    fun setTypeName(value: String) { type_name = value }

    fun getVodId(): String = vod_id
    fun getVodName(): String = vod_name
    fun getVodPic(): String = vod_pic
    fun getVodRemarks(): String = vod_remarks
    fun getVodPlayFrom(): String = vod_play_from
    fun getVodPlayUrl(): String = vod_play_url
}

/** Category bean (`class` array entries). */
class Class {

    @JvmField var type_id: String = ""
    @JvmField var type_name: String = ""
    @JvmField var type_flag: String = ""

    constructor()

    constructor(id: String, name: String) {
        type_id = id
        type_name = name
    }

    constructor(id: String, name: String, flag: String) {
        type_id = id
        type_name = name
        type_flag = flag
    }

    fun setTypeId(value: String) { type_id = value }
    fun setTypeName(value: String) { type_name = value }
    fun setTypeFlag(value: String) { type_flag = value }
    fun getTypeId(): String = type_id
    fun getTypeName(): String = type_name
}

/** Filter bean for categoryContent extend options. */
class Filter {

    @JvmField var key: String = ""
    @JvmField var name: String = ""
    @JvmField var value: List<Value> = emptyList()

    constructor()

    constructor(key: String, name: String, value: List<Value>) {
        this.key = key
        this.name = name
        this.value = value
    }

    class Value {
        @JvmField var name: String = ""
        @JvmField var value: String = ""

        constructor()

        constructor(name: String, value: String) {
            this.name = name
            this.value = value
        }
    }
}

/**
 * Reply envelope: home/category/detail/search/play JSON is built
 * through this in FongMi-style spiders, ending in [string].
 */
class Result {

    @JvmField var code: Int = 1
    @JvmField var msg: String = ""
    @JvmField var page: Int = 0
    @JvmField var pagecount: Int = 0
    @JvmField var limit: Int = 0
    @JvmField var total: Int = 0
    @JvmField var list: List<Vod>? = null

    @JvmField
    var `class`: List<Class>? = null

    @JvmField var filters: Map<String, List<Filter>>? = null
    @JvmField var parse: Int = 0
    @JvmField var jx: Int = 0
    @JvmField var url: String = ""
    @JvmField var header: Map<String, String>? = null
    @JvmField var playUrl: String = ""
    @JvmField var flag: String = ""
    @JvmField var danmaku: String = ""

    fun vod(list: List<Vod>): Result = apply { this.list = list }
    fun classes(list: List<Class>): Result = apply { this.`class` = list }
    fun setClasses(list: List<Class>): Result = classes(list)
    fun filters(map: Map<String, List<Filter>>): Result =
        apply { this.filters = map }

    fun page(page: Int, pagecount: Int, limit: Int, total: Int): Result =
        apply {
            this.page = page
            this.pagecount = pagecount
            this.limit = limit
            this.total = total
        }

    fun url(url: String): Result = apply { this.url = url }
    fun header(map: Map<String, String>): Result = apply { header = map }
    fun parse(parse: Int): Result = apply { this.parse = parse }
    fun msg(msg: String): Result = apply { this.msg = msg }

    /** JSON form; unset fields are omitted like the Gson original. */
    fun string(): String {
        val map = LinkedHashMap<String, Any?>()
        map["code"] = code
        if (msg.isNotEmpty()) map["msg"] = msg
        if (page > 0) map["page"] = page
        if (pagecount > 0) map["pagecount"] = pagecount
        if (limit > 0) map["limit"] = limit
        if (total > 0) map["total"] = total
        list?.let { map["list"] = it }
        `class`?.let { map["class"] = it }
        filters?.let { map["filters"] = it }
        if (url.isNotEmpty()) {
            map["parse"] = parse
            map["jx"] = jx
            map["url"] = url
        }
        header?.let { map["header"] = it }
        if (playUrl.isNotEmpty()) map["playUrl"] = playUrl
        if (flag.isNotEmpty()) map["flag"] = flag
        if (danmaku.isNotEmpty()) map["danmaku"] = danmaku
        return SpiderJson.stringify(map)
    }

    override fun toString(): String = string()

    companion object {
        @JvmStatic
        fun get(): Result = Result()

        @JvmStatic
        fun string(list: List<Vod>): String = Result().vod(list).string()

        @JvmStatic
        fun error(): String = Result().apply { code = 0 }.string()

        @JvmStatic
        fun error(msg: String): String =
            Result().apply {
                code = 0
                this.msg = msg
            }.string()
    }
}
