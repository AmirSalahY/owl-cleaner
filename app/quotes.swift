// Break-overlay messages. Data only — no logic lives here.
//
// Attribution matters, so these are pairs rather than bare strings: the
// overlay renders the author underneath. A custom message from settings has
// no author and overrides this list entirely.

struct BreakQuote {
    let text: String
    let author: String
}

let breakQuotes: [BreakQuote] = [
    .init(text: "The only way to do great work is to love what you do.", author: "Steve Jobs"),
    .init(text: "Choose a job you love, and you will never have to work a day in your life.", author: "Confucius"),
    .init(text: "Opportunities are usually disguised as hard work, so most people don't recognize them.", author: "Ann Landers"),
    .init(text: "Hard work beats talent when talent doesn't work hard.", author: "Tim Notke"),
    .init(text: "Success is not final, failure is not fatal: it is the courage to continue that counts.", author: "Winston Churchill"),
    .init(text: "Nothing will work unless you do.", author: "Maya Angelou"),
    .init(text: "Believe you can and you're halfway there.", author: "Theodore Roosevelt"),
    .init(text: "The future depends on what you do today.", author: "Mahatma Gandhi"),
    .init(text: "Don't watch the clock; do what it does. Keep going.", author: "Sam Levenson"),
    .init(text: "Pleasure in the job puts perfection in the work.", author: "Aristotle"),
    .init(text: "It always seems impossible until it's done.", author: "Nelson Mandela"),
    .init(text: "Work hard in silence, let your success be your noise.", author: "Frank Ocean"),
    .init(text: "Try not to become a man of success. Rather become a man of value.", author: "Albert Einstein"),
    .init(text: "The secret of getting ahead is getting started.", author: "Mark Twain"),
    .init(text: "I find that the harder I work, the more luck I seem to have.", author: "Thomas Jefferson"),
    .init(text: "Genius is one percent inspiration and ninety-nine percent perspiration.", author: "Thomas Edison"),
    .init(text: "The best way to predict the future is to create it.", author: "Peter Drucker"),
    .init(text: "Whether you think you can or you think you can't, you're right.", author: "Henry Ford"),
    .init(text: "Quality is not an act, it is a habit.", author: "Aristotle"),
    .init(text: "There are no secrets to success. It is the result of preparation, hard work, and learning from failure.", author: "Colin Powell"),
    .init(text: "You miss 100% of the shots you don't take.", author: "Wayne Gretzky"),
    .init(text: "Action is the foundational key to all success.", author: "Pablo Picasso"),
    .init(text: "Success is peace of mind, which is a direct result of self-satisfaction in knowing you made the effort to become the best of which you are capable.", author: "John Wooden"),
    .init(text: "The hard days are what make you stronger.", author: "Aly Raisman"),
    .init(text: "Without labor nothing flourishes.", author: "Sophocles"),
    .init(text: "The reward of a thing well done is to have done it.", author: "Ralph Waldo Emerson"),
    .init(text: "Start where you are. Use what you have. Do what you can.", author: "Arthur Ashe"),
    .init(text: "Never give up on a dream just because of the time it will take to accomplish it. The time will pass anyway.", author: "Earl Nightingale"),
    .init(text: "Perfection is not attainable, but if we chase perfection we can catch excellence.", author: "Vince Lombardi"),
    .init(text: "Success isn't always about greatness. It's about consistency. Consistent hard work leads to success.", author: "Dwayne Johnson"),
    .init(text: "If you really look closely, most overnight successes took a long time.", author: "Steve Jobs"),
    .init(text: "Dreams don't work unless you do.", author: "John C. Maxwell"),
    .init(text: "Concentrate all your thoughts upon the work in hand. The sun's rays do not burn until brought to a focus.", author: "Alexander Graham Bell"),
    .init(text: "No work is insignificant. All labor that uplifts humanity has dignity and importance.", author: "Martin Luther King Jr."),
    .init(text: "Success seems to be connected with action. Successful people keep moving. They make mistakes, but they don't quit.", author: "Conrad Hilton"),
    .init(text: "The dictionary is the only place where success comes before work.", author: "Vince Lombardi"),
    .init(text: "Go as far as you can see; when you get there, you'll be able to see further.", author: "Thomas Carlyle"),
    .init(text: "Talent is cheaper than table salt. What separates the talented individual from the successful one is a lot of hard work.", author: "Stephen King"),
    .init(text: "It's hard to beat a person who never gives up.", author: "Babe Ruth"),
    .init(text: "Hard work spotlights the character of people: some turn up their sleeves, some turn up their noses, and some don't turn up at all.", author: "Sam Ewing"),
    .init(text: "Great things in business are never done by one person. They're done by a team of people.", author: "Steve Jobs"),
    .init(text: "Patience, persistence, and perspiration make an unbeatable combination for success.", author: "Napoleon Hill"),
    .init(text: "Whatever you are, be a good one.", author: "Abraham Lincoln"),
    .init(text: "Work gives you meaning and purpose and life is empty without it.", author: "Stephen Hawking"),
    .init(text: "Success is the sum of small efforts, repeated day in and day out.", author: "Robert Collier"),
    .init(text: "Do not wait; the time will never be 'just right.' Start where you stand, and work with whatever tools you may have at your command.", author: "Napoleon Hill"),
    .init(text: "Build your own dreams, or someone else will hire you to build theirs.", author: "Farrah Gray"),
    .init(text: "The difference between ordinary and extraordinary is that little extra.", author: "Jimmy Johnson"),
    .init(text: "The only limit to our realization of tomorrow will be our doubts of today.", author: "Franklin D. Roosevelt"),
    .init(text: "Do what you have to do until you can do what you want to do.", author: "Oprah Winfrey"),
]
