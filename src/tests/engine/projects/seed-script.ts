import { UserRepository } from "./user-repository";
const repo: UserRepository = makeRepo();
function seed() {
  repo.find(1);
}
