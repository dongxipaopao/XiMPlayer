import Foundation
import Testing
@testable import TVCore

@Suite struct DoubanRatingTests {
    @Test func readsTheIDWikidataGives() {
        let json = #"{"head":{"vars":["d"]},"results":{"bindings":[{"d":{"type":"literal","value":"1889243"}}]}}"#
        #expect(DoubanRating.parseID(Data(json.utf8)) == "1889243")
    }

    @Test func noRowMeansNoID() {
        let json = #"{"results":{"bindings":[]}}"#
        #expect(DoubanRating.parseID(Data(json.utf8)) == nil)
        #expect(DoubanRating.parseID(Data("not json".utf8)) == nil)
    }

    @Test func anIDThatIsNotDigitsIsRefused() {
        let json = #"{"results":{"bindings":[{"d":{"value":"12/../x"}}]}}"#
        #expect(DoubanRating.parseID(Data(json.utf8)) == nil)
    }

    @Test func readsTheScoreAndCount() {
        let json = #"{"title":"x","rating":{"count":2238783,"max":10,"star_count":4.5,"value":9.4}}"#
        #expect(DoubanRating.parseScore(Data(json.utf8)) == DoubanRating.Score(value: 9.4, count: 2238783))
    }

    @Test func fewRatingsAndNoScoreSayNothing() {
        #expect(DoubanRating.parseScore(Data(#"{"rating":{"count":3,"value":9.9}}"#.utf8)) == nil)
        #expect(DoubanRating.parseScore(Data(#"{"rating":{"count":0,"value":0}}"#.utf8)) == nil)
        #expect(DoubanRating.parseScore(Data(#"{"rating":null}"#.utf8)) == nil)
    }

    // Douban's suggest search lists a series season by season; the year picks the right one, and the
    // original title (sub_title) matches as well as the Chinese one.
    @Test func suggestPicksTheSeasonTheYearNames() {
        let json = #"[{"type":"movie","id":"35774681","title":"怪奇物语 第五季","sub_title":"Stranger Things","year":"2025"},{"type":"movie","id":"26359270","title":"怪奇物语 第一季","sub_title":"Stranger Things","year":"2016"}]"#
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "怪奇物语", year: 2016) == "26359270")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "Stranger Things", year: 2016) == "26359270")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "Stranger Things", year: nil) == "35774681")
    }

    @Test func suggestRefusesPeopleAndStrangers() {
        let json = #"[{"type":"celebrity","id":"100","title":"吴京","year":""},{"type":"movie","id":"26266848","title":"流浪地球","sub_title":"The Wandering Earth","year":"2019"}]"#
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "吴京", year: nil) == nil)
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "流浪地球", year: 2019) == "26266848")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "The Wandering Earth", year: 2019) == "26266848")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "完全无关的名字", year: 2019) == nil)
        #expect(DoubanRating.parseSuggest(Data("not json".utf8), title: "流浪地球", year: 2019) == nil)
    }
}

@Test func bangumiSearchGivesTheScoreOfTheTitleNamed() {
    let json = """
    {"results":2,"list":[
      {"id":1,"name":"Sousou no Frieren","name_cn":"葬送的芙莉莲","air_date":"2023-09-29","rating":{"total":4000,"score":8.9}},
      {"id":2,"name":"Other","name_cn":"别的番","air_date":"2020-01-01","rating":{"total":500,"score":6.1}}]}
    """
    let data = Data(json.utf8)
    #expect(RatingBadges.parseBangumi(data, title: "葬送的芙莉莲", year: 2023)?.value == 8.9)
    #expect(RatingBadges.parseBangumi(data, title: "葬送的芙莉莲", year: 2010) == nil)
    #expect(RatingBadges.parseBangumi(data, title: "不存在", year: 2023) == nil)
}
