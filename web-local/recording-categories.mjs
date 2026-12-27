import {t} from './i18n.mjs';

// Shared Omi Structured category keys.
export const categories = new Map([
  ["personal", ["👤", "Personal"]],
  ["education", ["🎓", "Education"]],
  ["health", ["🩺", "Health"]],
  ["finance", ["💰", "Finance"]],
  ["legal", ["⚖️", "Law"]],
  ["philosophy", ["💭", "Philosophy"]],
  ["spiritual", ["🕊️", "Spirituality"]],
  ["science", ["🔬", "Science"]],
  ["entrepreneurship", ["🚀", "Entrepreneurship"]],
  ["parenting", ["🧸", "Parenting"]],
  ["romantic", ["❤️", "Romance"]],
  ["travel", ["✈️", "Travel"]],
  ["inspiration", ["✨", "Inspiration"]],
  ["technology", ["💻", "Technology"]],
  ["business", ["📊", "Business"]],
  ["social", ["👥", "Social"]],
  ["work", ["💼", "Work"]],
  ["sports", ["🏅", "Sports"]],
  ["politics", ["🏛️", "Politics"]],
  ["literature", ["📚", "Literature"]],
  ["history", ["📜", "History"]],
  ["architecture", ["🏗️", "Architecture"]],
  ["music", ["🎵", "Music"]],
  ["weather", ["🌤️", "Weather"]],
  ["news", ["📰", "News"]],
  ["entertainment", ["🎬", "Entertainment"]],
  ["psychology", ["🧠", "Psychology"]],
  ["real", ["🏠", "Real estate"]],
  ["design", ["🎨", "Design"]],
  ["family", ["🏡", "Family"]],
  ["economics", ["📈", "Economics"]],
  ["environment", ["🌿", "Environment"]],
  ["other", ["💬", "Other"]],
]);

export function categoryLabel(key) {
  const pair = categories.get(key);
  return pair ? `${pair[0]} ${t(pair[1])}` : '';
}
